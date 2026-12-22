defmodule Ixway.OrgTest do
  @moduledoc """
  The org model resolves identities to people by one precedence, places
  spend in the unit in force at its hour, conserves the ledger total, and
  refuses the two states the database exists to refuse — two valid bindings
  of one identity, two primary units at once.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Accounts.Scope
  alias Ixway.Execution.{App, Project}
  alias Ixway.Gateway.Keys
  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, Identity, RequestRecord, Spend}
  alias Ixway.Operator.Settings
  alias Ixway.Org
  alias Ixway.Org.{Backfill, PrincipalIdentity}
  alias Ixway.Pricing.Table
  alias Ixway.Query.Filter

  @priced_model "org-priced-model"

  setup do
    on_exit(fn -> Observe.sync() end)

    {:ok, _count} =
      Table.put_rows([
        %{
          pattern: @priced_model,
          usage_type: "input",
          usd_per_million: Decimal.new(3),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        },
        %{
          pattern: @priced_model,
          usage_type: "output",
          usd_per_million: Decimal.new(15),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        }
      ])

    :ok
  end

  describe "resolve/2" do
    test "asserted account beats the key's principal, which beats nothing" do
      {:ok, maya} = Org.create_principal(%{kind: "human", display_name: "Maya"})
      {:ok, harness} = Org.create_principal(%{kind: "agent", display_name: "laptop key"})
      {:ok, key, _} = Keys.create_key(%{name: "resolve-laptop"})
      key_id = key.id

      {:ok, _} =
        Org.claim_identity(%{principal_id: maya.id, kind: "account_uuid", value: "acct-b"})

      {:ok, _} =
        Org.claim_identity(%{principal_id: harness.id, kind: "virtual_key", value: key_id})

      mapping = Org.mapping()

      # A shared key used by a known person attributes to the person.
      assert Org.resolve(%{key_id: key_id, account_uuid: "acct-b"}, mapping) ==
               {:principal, maya.id}

      # The same key with no account falls back to the key's principal.
      assert Org.resolve(%{key_id: key_id, account_uuid: nil}, mapping) ==
               {:principal, harness.id}

      # An unknown account on a known key still attributes to the key's
      # principal rather than to nobody.
      assert Org.resolve(%{key_id: key_id, account_uuid: "stranger"}, mapping) ==
               {:principal, harness.id}

      assert Org.resolve(%{key_id: Ecto.UUID.generate(), account_uuid: nil}, mapping) ==
               :unattributed

      # The composite the rollup stores reads back the same way.
      assert Org.resolve(Spend.identity_value(key_id, "acct-b", nil, nil), mapping) ==
               {:principal, maya.id}

      assert Org.resolve("|||", mapping) == :unattributed
      assert Org.resolve(nil, mapping) == :unattributed
    end

    test "the asserted user beats the account, and the application comes after the key" do
      {:ok, ann} = Org.create_principal(%{kind: "human", display_name: "Ann"})
      {:ok, bob} = Org.create_principal(%{kind: "human", display_name: "Bob"})
      {:ok, harness} = Org.create_principal(%{kind: "agent", display_name: "shared key"})
      {:ok, conductor} = Org.create_principal(%{kind: "service", display_name: "conductor"})
      {:ok, key, _} = Keys.create_key(%{name: "resolve-shared"})
      key_id = key.id
      {:ok, unclaimed_key, _} = Keys.create_key(%{name: "resolve-unclaimed"})

      {:ok, _} =
        Org.claim_identity(%{principal_id: ann.id, kind: "asserted_user", value: "user-ann"})

      {:ok, _} =
        Org.claim_identity(%{principal_id: bob.id, kind: "account_uuid", value: "acct-bob"})

      {:ok, _} =
        Org.claim_identity(%{principal_id: harness.id, kind: "virtual_key", value: key_id})

      {:ok, _} =
        Org.claim_identity(%{principal_id: conductor.id, kind: "application", value: "conductor"})

      mapping = Org.mapping()

      # An OpenAI-dialect client naming a person resolves with no key mapping.
      assert Org.resolve(%{asserted_user: "user-ann"}, mapping) == {:principal, ann.id}

      # The client's own claim outranks the harness account and the key.
      assert Org.resolve(
               %{key_id: key_id, account_uuid: "acct-bob", asserted_user: "user-ann"},
               mapping
             ) == {:principal, ann.id}

      # An unbound assertion falls through to the next tier.
      assert Org.resolve(%{key_id: key_id, asserted_user: "stranger"}, mapping) ==
               {:principal, harness.id}

      # The key is the stronger signal than the application: a claimed key
      # keeps its traffic even when the application is mapped too...
      assert Org.resolve(%{key_id: key_id, application: "conductor"}, mapping) ==
               {:principal, harness.id}

      # ...and the application attributes through an unclaimed (or absent) key.
      assert Org.resolve(%{key_id: unclaimed_key.id, application: "conductor"}, mapping) ==
               {:principal, conductor.id}

      assert Org.resolve(%{application: "conductor"}, mapping) == {:principal, conductor.id}
      assert Org.resolve(%{application: "unmapped-app"}, mapping) == :unattributed

      assert Org.resolve(Spend.identity_value(nil, nil, "user-ann", "conductor"), mapping) ==
               {:principal, ann.id}
    end

    test "a released identity stops resolving; the row stays" do
      {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Released"})

      {:ok, identity} =
        Org.claim_identity(%{principal_id: person.id, kind: "account_uuid", value: "acct-r"})

      assert Org.resolve(%{account_uuid: "acct-r"}, Org.mapping()) == {:principal, person.id}

      {:ok, released} = Org.release_identity(identity.id)
      assert released.valid_until
      assert Org.resolve(%{account_uuid: "acct-r"}, Org.mapping()) == :unattributed
      assert Repo.get(PrincipalIdentity, identity.id)
    end

    test "parse_identity/1 splits the composite with blanks as nil" do
      assert Org.parse_identity("k|a|u|p") ==
               %{key_id: "k", account_uuid: "a", asserted_user: "u", application: "p"}

      assert Org.parse_identity("k|||") ==
               %{key_id: "k", account_uuid: nil, asserted_user: nil, application: nil}

      assert Org.parse_identity("|a||") ==
               %{key_id: nil, account_uuid: "a", asserted_user: nil, application: nil}

      # A composite stored before the application component existed.
      assert Org.parse_identity("|a|u") ==
               %{key_id: nil, account_uuid: "a", asserted_user: "u", application: nil}
    end
  end

  describe "identity bindings" do
    test "one (kind, value) binds to one principal at a time" do
      {:ok, a} = Org.create_principal(%{kind: "human", display_name: "A"})
      {:ok, b} = Org.create_principal(%{kind: "human", display_name: "B"})

      {:ok, first} =
        Org.claim_identity(%{principal_id: a.id, kind: "account_uuid", value: "acct-dup"})

      assert {:error, changeset} =
               Org.claim_identity(%{principal_id: b.id, kind: "account_uuid", value: "acct-dup"})

      assert "is already claimed by another principal" in errors_on(changeset)[:value]

      # Released, the value is free to be claimed by the other principal.
      {:ok, _} = Org.release_identity(first.id)

      assert {:ok, _} =
               Org.claim_identity(%{principal_id: b.id, kind: "account_uuid", value: "acct-dup"})
    end

    test "a binding needs a known kind and a known source" do
      {:ok, a} = Org.create_principal(%{kind: "human", display_name: "A"})

      assert {:error, changeset} =
               Org.claim_identity(%{principal_id: a.id, kind: "email", value: "x"})

      assert errors_on(changeset)[:kind]

      assert {:error, changeset} =
               Org.claim_identity(%{
                 principal_id: a.id,
                 kind: "device",
                 value: "x",
                 source: "guessed"
               })

      assert errors_on(changeset)[:source]
    end
  end

  describe "units and memberships" do
    test "a unit's path is materialized from its parent, unique per project" do
      {:ok, eng} = Org.create_unit(%{name: "Engineering", kind: "department"})
      assert eng.path == "/engineering"

      {:ok, platform} = Org.create_unit(%{name: "Platform Eng", kind: "team", parent_id: eng.id})
      assert platform.path == "/engineering/platform-eng"

      assert {:error, changeset} = Org.create_unit(%{name: "engineering"})
      assert errors_on(changeset)[:path]

      assert {:error, changeset} = Org.create_unit(%{name: "a/b"})
      assert errors_on(changeset)[:name]

      assert {:error, changeset} =
               Org.create_unit(%{name: "orphan", parent_id: Ecto.UUID.generate()})

      assert errors_on(changeset)[:parent_id]
    end

    test "renaming a unit moves every descendant's path with it" do
      {:ok, eng} = Org.create_unit(%{name: "Eng"})
      {:ok, platform} = Org.create_unit(%{name: "Platform", parent_id: eng.id})
      {:ok, infra} = Org.create_unit(%{name: "Infra", parent_id: platform.id})

      {:ok, renamed} = Org.update_unit(eng.id, %{name: "Engineering"})
      assert renamed.path == "/engineering"

      assert {:ok, %{path: "/engineering/platform"}} = Org.get_unit(platform.id)
      assert {:ok, %{path: "/engineering/platform/infra"}} = Org.get_unit(infra.id)
    end

    test "re-parenting a unit moves it and every descendant's path" do
      {:ok, eng} = Org.create_unit(%{name: "Eng"})
      {:ok, ops} = Org.create_unit(%{name: "Ops"})
      {:ok, platform} = Org.create_unit(%{name: "Platform", parent_id: eng.id})
      {:ok, infra} = Org.create_unit(%{name: "Infra", parent_id: platform.id})

      {:ok, moved} = Org.update_unit(platform.id, %{"parent_id" => ops.id})
      assert moved.parent_id == ops.id
      assert moved.path == "/ops/platform"
      assert {:ok, %{path: "/ops/platform/infra"}} = Org.get_unit(infra.id)

      {:ok, root} = Org.update_unit(platform.id, %{"parent_id" => ""})
      assert root.parent_id == nil
      assert root.path == "/platform"
      assert {:ok, %{path: "/platform/infra"}} = Org.get_unit(infra.id)

      # Leaving `parent_id` out keeps the unit where it is.
      {:ok, renamed} = Org.update_unit(infra.id, %{name: "Infrastructure"})
      assert renamed.path == "/platform/infrastructure"
    end

    test "a parent that would close a cycle is refused" do
      {:ok, eng} = Org.create_unit(%{name: "Eng"})
      {:ok, platform} = Org.create_unit(%{name: "Platform", parent_id: eng.id})
      {:ok, infra} = Org.create_unit(%{name: "Infra", parent_id: platform.id})

      for parent <- [eng, platform, infra] do
        assert {:error, changeset} = Org.update_unit(eng.id, %{parent_id: parent.id})

        assert "cannot be the unit itself or one of its sub-units" in errors_on(changeset)[
                 :parent_id
               ]
      end

      assert {:error, changeset} = Org.update_unit(eng.id, %{parent_id: Ecto.UUID.generate()})
      assert errors_on(changeset)[:parent_id]

      assert {:ok, %{parent_id: nil, path: "/eng"}} = Org.get_unit(eng.id)
      assert {:ok, %{path: "/eng/platform/infra"}} = Org.get_unit(infra.id)
    end

    test "moving a principal closes the membership in force and refuses an overlap" do
      {:ok, a} = Org.create_unit(%{name: "A"})
      {:ok, b} = Org.create_unit(%{name: "B"})
      {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Mover"})

      t0 = DateTime.add(DateTime.utc_now(), -3600, :second)
      t1 = DateTime.add(DateTime.utc_now(), -1800, :second)

      {:ok, first} =
        Org.create_membership(%{principal_id: person.id, org_unit_id: a.id, valid_from: t0})

      {:ok, second} =
        Org.create_membership(%{principal_id: person.id, org_unit_id: b.id, valid_from: t1})

      [^second, closed] = Org.list_memberships(person.id)
      assert closed.id == first.id
      assert DateTime.compare(closed.valid_until, t1) == :eq

      # Back-dated under the closed one: the exclusion constraint, not the
      # close, is what refuses this — the honest guard the schema promised.
      assert {:error, changeset} =
               Org.create_membership(%{
                 principal_id: person.id,
                 org_unit_id: a.id,
                 valid_from: DateTime.add(t0, 600, :second),
                 valid_until: DateTime.add(t0, 1200, :second)
               })

      assert errors_on(changeset)[:org_unit_id]

      mapping = Org.mapping()
      assert Org.unit_at(mapping, person.id, DateTime.add(t0, 60, :second)).id == a.id
      assert Org.unit_at(mapping, person.id, DateTime.add(t1, 60, :second)).id == b.id
      assert Org.unit_at(mapping, person.id, DateTime.add(t0, -60, :second)) == nil
    end

    test "tree/1 nests units and counts current members" do
      {:ok, eng} = Org.create_unit(%{name: "Eng"})
      {:ok, platform} = Org.create_unit(%{name: "Platform", parent_id: eng.id})
      {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Member"})
      {:ok, _} = Org.create_membership(%{principal_id: person.id, org_unit_id: platform.id})

      assert [%{unit: %{id: root_id}, members: 0, children: [child]}] =
               Enum.filter(Org.tree(), &(&1.unit.id == eng.id))

      assert root_id == eng.id
      assert child.unit.id == platform.id
      assert child.members == 1
    end
  end

  describe "ensure_key_principals/0" do
    test "seeds one principal per key, service for roled keys, and is idempotent" do
      {:ok, plain, _} =
        Keys.create_key(%{name: "seed-plain-#{System.unique_integer([:positive])}"})

      {:ok, labeler, _} =
        Keys.create_key(%{
          name: "seed-labeler-#{System.unique_integer([:positive])}",
          role: "extraction"
        })

      :ok = Org.ensure_key_principals()
      :ok = Org.ensure_key_principals()

      mapping = Org.mapping()
      assert {:principal, plain_id} = Org.resolve(%{key_id: plain.id}, mapping)
      assert {:principal, labeler_id} = Org.resolve(%{key_id: labeler.id}, mapping)

      assert mapping.principals[plain_id].kind == "agent"
      assert mapping.principals[plain_id].display_name == plain.name
      assert mapping.principals[labeler_id].kind == "service"

      assert Enum.count(mapping.principals, fn {_id, p} -> p.display_name == plain.name end) == 1

      [binding] = Org.list_identities() |> Enum.filter(&(&1.value == plain.id))
      assert binding.source == "key_default"
    end

    test "ensure_application_principals/0 seeds a service principal per seen application" do
      now = DateTime.utc_now()
      tag = System.unique_integer([:positive])
      app = "seed-app-#{tag}"

      # Seen on the ledger through `x-ixway-application`...
      settle!(
        requested_at: DateTime.add(now, -60, :second),
        requested_model: @priced_model,
        resolved_model: @priced_model,
        application_name: app,
        usage_override: %{"input_tokens" => 10, "output_tokens" => 2}
      )

      Observe.sync()

      # ...and declared by the execution plane without a request yet.
      declared = "declared-app-#{tag}"

      Repo.insert!(%App{
        project_id: Project.default_id(),
        name: declared,
        first_seen_at: now,
        last_seen_at: now
      })

      :ok = Org.ensure_application_principals()
      :ok = Org.ensure_application_principals()

      mapping = Org.mapping()
      assert {:principal, seen_id} = Org.resolve(%{application: app}, mapping)
      assert {:principal, declared_id} = Org.resolve(%{application: declared}, mapping)
      assert mapping.principals[seen_id].kind == "service"
      assert mapping.principals[seen_id].display_name == app
      assert mapping.principals[declared_id].display_name == declared

      assert Enum.count(mapping.principals, fn {_id, p} -> p.display_name == app end) == 1

      [binding] = Org.list_identities() |> Enum.filter(&(&1.value == app))
      assert binding.kind == "application"
      assert binding.source == "application_default"

      # The seed never displaces a claim an operator made first.
      {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Owner"})
      claimed = "claimed-app-#{tag}"

      {:ok, _} =
        Org.claim_identity(%{principal_id: person.id, kind: "application", value: claimed})

      Repo.insert!(%App{
        project_id: Project.default_id(),
        name: claimed,
        first_seen_at: now,
        last_seen_at: now
      })

      :ok = Org.ensure_application_principals()
      assert Org.resolve(%{application: claimed}, Org.mapping()) == {:principal, person.id}
    end

    test "Admin.create_key seeds the principal on mint" do
      {:ok, key, _token} =
        Ixway.Admin.create_key(%{name: "mint-seed-#{System.unique_integer([:positive])}"})

      assert {:principal, _id} = Org.resolve(%{key_id: key.id}, Org.mapping())
    end
  end

  describe "spend/2" do
    test "conserves the ledger and places each hour in the unit in force then" do
      now = DateTime.utc_now()
      %{key: key, other_key: other_key} = settle_corpus!(now)

      {:ok, old_unit} = Org.create_unit(%{name: "Old team"})
      {:ok, new_unit} = Org.create_unit(%{name: "New team"})
      {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Mover"})

      {:ok, _} =
        Org.claim_identity(%{principal_id: person.id, kind: "account_uuid", value: "acct-1"})

      # In the old unit until just before the current hour began, then the
      # new one: a bucket is placed by the unit in force at its *hour start*,
      # so the two-hour-old bucket lands in the old team and the current
      # hour's bucket in the new.
      move_at = now |> beginning_of_hour() |> DateTime.add(-1, :second)

      {:ok, _} =
        Org.create_membership(%{
          principal_id: person.id,
          org_unit_id: old_unit.id,
          valid_from: DateTime.add(now, -30 * 3600, :second)
        })

      {:ok, _} =
        Org.create_membership(%{
          principal_id: person.id,
          org_unit_id: new_unit.id,
          valid_from: move_at
        })

      # The other key's principal (seeded) has no unit: unplaced, still counted.
      :ok = Org.ensure_key_principals()

      from = DateTime.add(now, -3 * 3600 - 613, :second)
      spend = Org.spend(from)
      expected = raw_totals(from)

      assert spend.total.requests == expected.requests
      assert Decimal.compare(spend.total.cost_usd, expected.cost_usd) == :eq

      tree_requests =
        Enum.sum(Enum.map(spend.units, & &1.totals.requests)) +
          spend.unplaced.totals.requests + spend.unattributed.totals.requests

      assert tree_requests == expected.requests

      old = Enum.find(spend.units, &(&1.unit.id == old_unit.id))
      new = Enum.find(spend.units, &(&1.unit.id == new_unit.id))
      assert old.totals.requests == 1
      assert new.totals.requests == 1

      assert Decimal.compare(
               Decimal.add(old.totals.cost_usd, new.totals.cost_usd),
               person_cost(from)
             ) == :eq

      assert [%{principal: %{id: old_pid}}] = old.principals
      assert [%{principal: %{id: new_pid}}] = new.principals
      assert old_pid == person.id and new_pid == person.id

      # `key` carried no account on its third request: it resolves to the
      # key's seeded principal, which has no unit — unplaced, not lost.
      assert Enum.any?(spend.unplaced.principals, &(&1.principal.display_name == key.name))
      assert Enum.any?(spend.unplaced.principals, &(&1.principal.display_name == other_key.name))

      # The request with no key and no account is the one unattributed row.
      assert spend.unattributed.totals.requests == 1
      assert spend.unattributed.identities == ["|||"]
    end

    test "fold_slices/3 reads the overview's folded slices the same way" do
      {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Folded"})

      {:ok, _} =
        Org.claim_identity(%{principal_id: person.id, kind: "account_uuid", value: "acct-f"})

      {:ok, key, _} = Keys.create_key(%{name: "folded-source"})
      key_id = key.id

      slices = [
        slice(Spend.identity_value(key_id, "acct-f", nil, nil), 2, Decimal.new("1.5")),
        slice(Spend.identity_value(key_id, nil, nil, nil), 1, nil),
        slice(nil, 3, Decimal.new("0.25"))
      ]

      mapping = Org.mapping()
      spend = Org.fold_slices(slices, mapping)

      assert [%{principal: %{id: pid}, totals: %{requests: 2}}] = spend.principals
      assert pid == person.id
      assert spend.unattributed.totals.requests == 4
      assert Decimal.compare(spend.unattributed.totals.cost_usd, Decimal.new("0.25")) == :eq
      assert spend.total.requests == 6

      assert [%{key_id: ^key_id, account_uuid: nil}] = Org.unclaimed(slices, mapping)
    end
  end

  describe "period over period" do
    test "previous_window/2 is the window of the same length ending where this one starts" do
      now = ~U[2026-08-28 12:00:00Z]
      week = %{Filter.new(:requests) | time_range: %{window: :week, from: nil, to: nil}}

      assert %Filter{time_range: %{window: nil, from: from, to: to}} =
               Org.previous_window(week, now)

      assert to == DateTime.add(now, -7, :day)
      assert from == DateTime.add(now, -14, :day)

      explicit = %{
        Filter.new(:requests)
        | time_range: %{window: nil, from: ~U[2026-08-10 00:00:00Z], to: ~U[2026-08-12 00:00:00Z]}
      }

      assert %Filter{time_range: %{from: ~U[2026-08-08 00:00:00Z], to: ~U[2026-08-10 00:00:00Z]}} =
               Org.previous_window(explicit, now)

      # An open lower bound has no previous.
      assert Org.previous_window(Filter.new(:requests), now) == nil

      all = %{Filter.new(:requests) | time_range: %{window: :all, from: nil, to: nil}}
      assert Org.previous_window(all, now) == nil

      # The clauses survive the shift: the previous window is the same scope.
      scoped = Filter.put(week, {:principal, :eq, "p-1"})
      assert Filter.clauses(Org.previous_window(scoped, now)) == [{:principal, :eq, "p-1"}]
    end

    test "deltas/3 reads the same figures over the previous window" do
      now = DateTime.utc_now()
      key = new_key!("delta-key")

      # Two priced requests in the last day, one in the day before.
      for offset <- [-2 * 3600, -3 * 3600] do
        settle!(
          requested_at: DateTime.add(now, offset, :second),
          requested_model: @priced_model,
          resolved_model: @priced_model,
          key: key,
          account_uuid: "acct-d",
          usage_override: %{"input_tokens" => 1000, "output_tokens" => 200}
        )
      end

      settle!(
        requested_at: DateTime.add(now, -30 * 3600, :second),
        requested_model: @priced_model,
        resolved_model: @priced_model,
        key: key,
        account_uuid: "acct-d",
        usage_override: %{"input_tokens" => 1000, "output_tokens" => 200}
      )

      Observe.sync()
      :ok = Spend.rebuild()

      day = %{Filter.new(:requests) | time_range: %{window: :day, from: nil, to: nil}}
      current = Org.spend(day)

      deltas =
        Org.deltas(
          day,
          %{spend: current.total.cost_usd, sessions: 0, outputs: 0, waste: nil},
          now: now
        )

      assert %{spend: spend, sessions: sessions, outputs: outputs, waste: waste} = deltas
      assert Decimal.compare(spend.current, Decimal.mult(spend.previous, 2)) == :eq
      assert_in_delta spend.change, 1.0, 0.0001
      # Nothing on either side: no change to state.
      assert sessions == %{current: 0, previous: 0, change: nil}
      assert outputs == %{current: 0, previous: 0, change: nil}
      assert waste.change == nil

      # Saved and the unpriced count ride along when the caller states them,
      # each against the previous window's figure; unstated, they compare
      # nothing rather than an invented zero.
      assert %{current: nil, change: nil} = deltas.saved
      assert deltas.unpriced.previous == 0

      stated =
        Org.deltas(
          day,
          %{
            spend: current.total.cost_usd,
            sessions: 0,
            outputs: 0,
            waste: nil,
            saved: current.total.saving_usd,
            unpriced: 0
          },
          now: now
        )

      assert stated.unpriced == %{current: 0, previous: 0, change: nil}
      assert stated.saved.current == current.total.saving_usd

      assert Org.deltas(Filter.new(:requests), %{spend: nil, sessions: 0, outputs: 0, waste: nil}) ==
               nil
    end
  end

  describe "backfill" do
    test "lifts the opening request's account, device, asserted user and harness onto the session" do
      now = DateTime.utc_now()

      settle!(
        requested_at: DateTime.add(now, -120, :second),
        requested_model: @priced_model,
        resolved_model: @priced_model,
        account_uuid: "acct-bf",
        device_id: "dev-bf",
        asserted_user: "user-bf",
        usage_override: %{"input_tokens" => 10, "output_tokens" => 2}
      )

      Observe.sync()

      # Tests do not run Oban, so derive by hand: open the session the way
      # `Derive` would and point the settled row at it, then wipe the columns
      # `open/1` wrote to prove the backfill alone restores the same answer.
      opened =
        Identity.resolve(%{
          session_id: "bf-#{System.unique_integer([:positive])}",
          virtual_key_id: nil,
          requested_at: now
        })

      {1, _} =
        Repo.update_all(
          from(r in "gateway_requests", where: r.account_uuid == "acct-bf"),
          set: [derived_session_id: Ecto.UUID.dump!(opened.session_id)]
        )

      Repo.update_all("sessions",
        set: [account_uuid: nil, device_id: nil, asserted_user: nil, harness: nil]
      )

      assert Backfill.sessions() == 1

      session =
        Repo.one!(
          from s in "sessions",
            where: s.account_uuid == "acct-bf",
            select: %{
              device_id: s.device_id,
              asserted_user: s.asserted_user,
              harness: s.harness,
              harness_source: s.harness_source
            }
        )

      assert session.device_id == "dev-bf"
      assert session.asserted_user == "user-bf"
      assert session.harness == "claude_code"
      assert session.harness_source == "inferred"
      # Idempotent: nothing left to rewrite.
      assert Backfill.sessions() == 0
    end
  end

  describe "enterprise_posture_checked/2" do
    import Ixway.AccountsFixtures

    test "writes through the checked path: a role without privacy configuration writes nothing" do
      finance = Scope.for_user(user_fixture(%{role: "finance"}))

      assert {:error, "insights.min_group_size", :forbidden} =
               Org.enterprise_posture_checked(finance, "test")

      assert {:ok, %{source: :default}} = Settings.resolve("insights.min_group_size")
    end

    test "an owner applies the preset as two audited writes under their id" do
      owner = user_fixture(%{role: "owner"})
      assert :ok = Org.enterprise_posture_checked(Scope.for_user(owner), "test")

      assert Settings.value!("insights.min_group_size") == 10
      assert Settings.value!("insights.individual_narratives") == false

      assert Ixway.Repo.get!(Ixway.Operator.Setting, "insights.min_group_size").updated_by_id ==
               owner.id

      {:ok, _} = Settings.reset("insights.min_group_size", nil, "test")
      {:ok, _} = Settings.reset("insights.individual_narratives", nil, "test")
    end
  end

  ## Fixtures

  defp slice(value, requests, cost) do
    %{
      value: value,
      label: value || "unattributed",
      requests: requests,
      unpriced: if(cost, do: 0, else: requests),
      cost_usd: cost,
      saving_usd: nil,
      input_tokens: requests * 10,
      output_tokens: requests * 2
    }
  end

  defp settle!(attrs) do
    {session_attrs, attrs} = Keyword.split(attrs, [:account_uuid, :device_id, :asserted_user])
    {assertions, attrs} = Keyword.split(attrs, [:application_name])

    base = %Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      session:
        Map.merge(
          %{
            id: "org-#{System.unique_integer([:positive])}",
            agent_id: nil,
            parent: nil,
            source: "client_header",
            assertions: Map.new(assertions)
          },
          Map.new(session_attrs)
        ),
      request_body: ~s({"model":"org","messages":[]}),
      egress_path: :passthrough
    }

    Observe.emit(struct!(base, attrs))
  end

  defp new_key!(name) do
    {:ok, key, _token} = Keys.create_key(%{name: "#{name}-#{System.unique_integer([:positive])}"})
    key
  end

  # One person on one key across two hours (acct-1), the same key with no
  # account, a second key with no account, and a request with nothing.
  defp settle_corpus!(now) do
    key = new_key!("org-key")
    other_key = new_key!("org-other")
    two_hours = DateTime.add(now, -7200, :second)
    one_hour = DateTime.add(now, -3600, :second)

    settle!(
      requested_at: two_hours,
      requested_model: @priced_model,
      resolved_model: @priced_model,
      key: key,
      account_uuid: "acct-1",
      usage_override: %{"input_tokens" => 1000, "output_tokens" => 200}
    )

    # At `now` exactly, so its bucket is the current hour whatever the
    # minute — a minute earlier would cross the hour boundary near :00.
    settle!(
      requested_at: now,
      requested_model: @priced_model,
      resolved_model: @priced_model,
      key: key,
      account_uuid: "acct-1",
      usage_override: %{"input_tokens" => 500, "output_tokens" => 100}
    )

    settle!(
      requested_at: one_hour,
      requested_model: @priced_model,
      resolved_model: @priced_model,
      key: key,
      usage_override: %{"input_tokens" => 50, "output_tokens" => 5}
    )

    settle!(
      requested_at: DateTime.add(now, -30, :second),
      requested_model: @priced_model,
      resolved_model: @priced_model,
      key: other_key,
      usage_override: %{"input_tokens" => 10, "output_tokens" => 2}
    )

    settle!(
      requested_at: DateTime.add(now, -20, :second),
      requested_model: @priced_model,
      resolved_model: @priced_model,
      usage_override: %{"input_tokens" => 10, "output_tokens" => 2}
    )

    Observe.sync()
    %{key: key, other_key: other_key}
  end

  defp raw_totals(from) do
    Repo.one(
      from r in RequestRecord,
        where: r.requested_at >= ^from,
        select: %{requests: count(r.id), cost_usd: sum(r.cost_usd)}
    )
  end

  defp person_cost(from) do
    Repo.one(
      from r in RequestRecord,
        where: r.requested_at >= ^from and r.account_uuid == "acct-1",
        select: sum(r.cost_usd)
    )
  end

  defp beginning_of_hour(%DateTime{} = at) do
    at |> DateTime.truncate(:second) |> Map.merge(%{minute: 0, second: 0})
  end
end
