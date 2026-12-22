defmodule Ixway.Org.IdentityClauseTest do
  @moduledoc """
  The `principal` and `org_unit` filter dimensions select exactly the
  requests `Ixway.Org.resolve/2` attributes to those principals.

  `Org.resolve/2` is the one precedence — the asserted user, then the
  account, then the key's principal, then the application's, then nobody —
  and `Org.identity_clause/4` is that precedence as SQL. The two can drift silently: a clause that forgot the "not someone
  else's account" guard would hand a shared key's asserted traffic to the
  key's service principal as well as to the person, and every per-person
  figure on a filtered page would double-count. So for every principal set
  the URL can name — one person, several, a unit and its descendants, the
  unattributed remainder — the set of ledger rows the clause selects must
  equal the set resolution attributes there.
  """

  use Ixway.DataCase, async: true, group: :org_fixture

  alias Ixway.GatewayFixtures
  alias Ixway.Observe.{Ledger, RequestRecord}
  alias Ixway.Org
  alias Ixway.Query.Filter

  @now DateTime.utc_now()

  setup do
    shared = GatewayFixtures.stored_key!(%{name: "clause-shared"})
    personal = GatewayFixtures.stored_key!(%{name: "clause-personal"})
    orphan = GatewayFixtures.stored_key!(%{name: "clause-orphan"})

    # Minting a key seeds an agent principal for it; the orphan key's is
    # released so the key resolves to nobody.
    Org.ensure_key_principals()

    {:ok, orphan_identity} =
      Org.list_identities()
      |> Enum.find(&(&1.kind == "virtual_key" and &1.value == orphan.id))
      |> then(&Org.release_identity(&1.id))

    assert orphan_identity.valid_until

    {:ok, ann} = Org.create_principal(%{kind: "human", display_name: "Ann"})
    {:ok, bob} = Org.create_principal(%{kind: "human", display_name: "Bob"})
    {:ok, conductor} = Org.create_principal(%{kind: "service", display_name: "conductor"})

    {:ok, _} =
      Org.claim_identity(%{principal_id: ann.id, kind: "account_uuid", value: "acct-ann"})

    {:ok, _} =
      Org.claim_identity(%{principal_id: bob.id, kind: "account_uuid", value: "acct-bob"})

    # Ann also asserts herself the OpenAI way; conductor is an application.
    {:ok, _} =
      Org.claim_identity(%{principal_id: ann.id, kind: "asserted_user", value: "user-ann"})

    {:ok, _} =
      Org.claim_identity(%{principal_id: conductor.id, kind: "application", value: "conductor"})

    # Bob owns the personal key outright: its seeded principal is released
    # and the key rebound to him, so a bare request on it is his.
    {:ok, seeded} =
      Org.list_identities()
      |> Enum.find(&(&1.kind == "virtual_key" and &1.value == personal.id))
      |> then(&Org.release_identity(&1.id))

    assert seeded.valid_until

    {:ok, _} =
      Org.claim_identity(%{principal_id: bob.id, kind: "virtual_key", value: personal.id})

    # The tree: Engineering > Platform, with Ann in Platform and Bob in
    # Engineering itself; the shared key's principal is in no unit.
    {:ok, engineering} = Org.create_unit(%{name: "Engineering", kind: "department"})

    {:ok, platform} =
      Org.create_unit(%{name: "Platform", kind: "team", parent_id: engineering.id})

    {:ok, _} = Org.create_membership(%{principal_id: ann.id, org_unit_id: platform.id})
    {:ok, _} = Org.create_membership(%{principal_id: bob.id, org_unit_id: engineering.id})

    rows =
      [
        # {key, account, asserted user, application}
        # The shared key, asserted by each person and by nobody.
        {shared, "acct-ann", nil, nil},
        {shared, "acct-bob", nil, nil},
        {shared, nil, nil, nil},
        # A stranger's account on the shared key attributes to the key.
        {shared, "acct-stranger", nil, nil},
        # Bob's own key, bare and asserted.
        {personal, nil, nil, nil},
        {personal, "acct-bob", nil, nil},
        # Ann on Bob's key is still Ann.
        {personal, "acct-ann", nil, nil},
        # A key bound to nobody: unattributed unless the account says who.
        {orphan, nil, nil, nil},
        {orphan, "acct-ann", nil, nil},
        # No key at all.
        {nil, nil, nil, nil},
        {nil, "acct-bob", nil, nil},
        # The asserted user outranks the account and the key; a stranger's
        # assertion falls through to the account.
        {shared, "acct-bob", "user-ann", nil},
        {personal, nil, "user-ann", nil},
        {nil, nil, "user-ann", nil},
        {shared, "acct-bob", "user-stranger", nil},
        # The application attributes only through a key nobody claims.
        {shared, nil, nil, "conductor"},
        {orphan, nil, nil, "conductor"},
        {nil, nil, "user-stranger", "conductor"},
        {nil, nil, nil, "other-app"}
      ]
      |> Enum.with_index()
      |> Enum.map(fn {{key, account, user, app}, n} ->
        insert_request(key, account, user, app, n)
      end)

    mapping = Org.mapping()
    shared_principal = elem(Org.resolve(%{key_id: shared.id}, mapping), 1)

    %{
      rows: rows,
      mapping: mapping,
      ann: ann.id,
      bob: bob.id,
      conductor: conductor.id,
      shared_principal: shared_principal,
      engineering: engineering.id,
      platform: platform.id
    }
  end

  defp insert_request(key, account, user, app, n) do
    at = DateTime.add(@now, -n, :minute)

    Repo.insert!(%RequestRecord{
      virtual_key_id: key && key.id,
      account_uuid: account,
      asserted_user: user,
      application_name: app,
      status: "ok",
      http_status: 200,
      requested_model: "m",
      resolved_model: "m",
      backend_id: "alpha",
      ingress_dialect: "anthropic",
      egress_path: "passthrough",
      request_class: "main",
      requested_at: at,
      completed_at: at,
      cost_usd: Decimal.new("0.01"),
      idempotency_key: :crypto.hash(:sha256, "clause-#{n}"),
      chain_id: "clause-chain",
      chain_seq: n,
      row_hash: :crypto.hash(:sha256, "clause-row-#{n}"),
      hash_version: 1,
      inserted_at: at
    })
  end

  # What the clause selects, through the same reader the pages use.
  defp selected(leaf) do
    Filter.new(:requests)
    |> Filter.put(leaf)
    |> then(&Ledger.recent(filter: &1, limit: 500))
    |> MapSet.new(& &1.id)
  end

  # What resolution attributes to the principal set, row by row.
  defp attributed(rows, mapping, principal_ids) do
    wanted = MapSet.new(principal_ids)

    rows
    |> Enum.filter(fn row ->
      identity = %{
        key_id: row.virtual_key_id,
        account_uuid: row.account_uuid,
        asserted_user: row.asserted_user,
        application: row.application_name
      }

      case Org.resolve(identity, mapping) do
        {:principal, id} -> MapSet.member?(wanted, id)
        :unattributed -> MapSet.member?(wanted, :unattributed)
      end
    end)
    |> MapSet.new(& &1.id)
  end

  test "the principal clause selects exactly the requests resolve/2 attributes to those principals",
       ctx do
    all = MapSet.new(ctx.rows, & &1.id)

    for {leaf, principals} <- [
          {{:principal, :eq, ctx.ann}, [ctx.ann]},
          {{:principal, :eq, ctx.bob}, [ctx.bob]},
          {{:principal, :eq, ctx.shared_principal}, [ctx.shared_principal]},
          {{:principal, :eq, ctx.conductor}, [ctx.conductor]},
          {{:principal, :in, [ctx.ann, ctx.bob]}, [ctx.ann, ctx.bob]},
          {{:principal, :eq, Org.unattributed_value()}, [:unattributed]},
          {{:principal, :in, [ctx.bob, Org.unattributed_value()]}, [ctx.bob, :unattributed]},
          {{:principal, :exists, true}, [ctx.ann, ctx.bob, ctx.shared_principal, ctx.conductor]},
          {{:principal, :exists, false}, [:unattributed]}
        ] do
      expected = attributed(ctx.rows, ctx.mapping, principals)
      assert selected(leaf) == expected, "disagreement on #{inspect(leaf)}"
      # Every set is a real slice — the corpus was built so none is empty
      # or everything.
      assert MapSet.size(expected) > 0 and expected != all, "#{inspect(leaf)} is not a slice"
    end

    # The negations are the complements.
    assert selected({:principal, :neq, ctx.ann}) ==
             MapSet.difference(all, attributed(ctx.rows, ctx.mapping, [ctx.ann]))

    assert selected({:principal, :nin, [ctx.ann, Org.unattributed_value()]}) ==
             MapSet.difference(all, attributed(ctx.rows, ctx.mapping, [ctx.ann, :unattributed]))

    # And the four principals plus the unattributed remainder partition
    # the corpus: nothing is counted twice, nothing is lost.
    parts = [
      selected({:principal, :eq, ctx.ann}),
      selected({:principal, :eq, ctx.bob}),
      selected({:principal, :eq, ctx.shared_principal}),
      selected({:principal, :eq, ctx.conductor}),
      selected({:principal, :eq, Org.unattributed_value()})
    ]

    assert Enum.sum(Enum.map(parts, &MapSet.size/1)) == MapSet.size(all)
    assert Enum.reduce(parts, MapSet.new(), &MapSet.union/2) == all
  end

  test "a shared key's asserted request is its person's, never also the key's", ctx do
    [shared_asserted_by_ann] =
      Enum.filter(ctx.rows, &(&1.account_uuid == "acct-ann" and &1.virtual_key_id != nil))
      |> Enum.take(1)

    assert MapSet.member?(selected({:principal, :eq, ctx.ann}), shared_asserted_by_ann.id)

    refute MapSet.member?(
             selected({:principal, :eq, ctx.shared_principal}),
             shared_asserted_by_ann.id
           )
  end

  test "an asserted user is its person's whatever the key or account said", ctx do
    asserted =
      Enum.filter(ctx.rows, &(&1.asserted_user == "user-ann")) |> MapSet.new(& &1.id)

    assert MapSet.size(asserted) == 3
    assert MapSet.subset?(asserted, selected({:principal, :eq, ctx.ann}))
    assert MapSet.disjoint?(asserted, selected({:principal, :eq, ctx.bob}))
    assert MapSet.disjoint?(asserted, selected({:principal, :eq, ctx.shared_principal}))
  end

  test "an application attributes through an unclaimed key and never over a claimed one", ctx do
    [on_shared] =
      Enum.filter(
        ctx.rows,
        &(&1.application_name == "conductor" and &1.virtual_key_id == hd(ctx.rows).virtual_key_id)
      )

    [on_orphan] =
      Enum.filter(
        ctx.rows,
        &(&1.application_name == "conductor" and
            &1.virtual_key_id not in [nil, hd(ctx.rows).virtual_key_id])
      )

    [no_key] =
      Enum.filter(ctx.rows, &(&1.application_name == "conductor" and is_nil(&1.virtual_key_id)))

    [other] = Enum.filter(ctx.rows, &(&1.application_name == "other-app"))

    conductor = selected({:principal, :eq, ctx.conductor})
    assert MapSet.member?(conductor, on_orphan.id)
    assert MapSet.member?(conductor, no_key.id)
    refute MapSet.member?(conductor, on_shared.id)
    assert MapSet.member?(selected({:principal, :eq, ctx.shared_principal}), on_shared.id)
    assert MapSet.member?(selected({:principal, :eq, Org.unattributed_value()}), other.id)
  end

  test "an org unit selects its members and its descendants' members, as placed now", ctx do
    # Platform holds Ann; Engineering holds Bob and, beneath it, Ann.
    assert selected({:org_unit, :eq, ctx.platform}) ==
             attributed(ctx.rows, ctx.mapping, [ctx.ann])

    assert selected({:org_unit, :eq, ctx.engineering}) ==
             attributed(ctx.rows, ctx.mapping, [ctx.ann, ctx.bob])

    # Naming both units is the union, not a double count.
    assert selected({:org_unit, :in, [ctx.platform, ctx.engineering]}) ==
             attributed(ctx.rows, ctx.mapping, [ctx.ann, ctx.bob])

    # Placed anywhere: the shared key's principal is in no unit.
    assert selected({:org_unit, :exists, true}) ==
             attributed(ctx.rows, ctx.mapping, [ctx.ann, ctx.bob])

    # Outside Engineering: the key's principal and the unattributed rows.
    all = MapSet.new(ctx.rows, & &1.id)

    assert selected({:org_unit, :neq, ctx.engineering}) ==
             MapSet.difference(all, attributed(ctx.rows, ctx.mapping, [ctx.ann, ctx.bob]))

    # A unit nobody is in, or that does not exist, selects nothing rather
    # than everything.
    {:ok, empty} = Org.create_unit(%{name: "Empty", kind: "team"})
    assert selected({:org_unit, :eq, empty.id}) == MapSet.new()
    assert selected({:org_unit, :eq, Ecto.UUID.generate()}) == MapSet.new()
  end
end
