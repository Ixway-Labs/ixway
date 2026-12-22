defmodule Ixway.Org.RoutingPolicyAuditTest do
  @moduledoc """
  ADR-0086 decision 6, from both sides (ADR-0015): each part is shown clean on
  a seeded corpus and then red after one deliberate break.

  Rows are seeded directly, the way `Ixway.Observe.RoutingAuditTest` seeds
  them: this check reads the `routing_decision` maps the plug records, and the
  ones it exists to find are ones a correct projection would never produce.

  The provenance cases are the reason the recorded `policy` map holds ids and
  a path rather than a name. Memberships and identities are effective-dated,
  so "could this key have resolved to that subject *at `requested_at`*" is an
  exact question — and each case here moves exactly one date across it.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Org
  alias Ixway.Org.Audit

  setup :configure_intent

  setup do
    {:ok, key, _token} = Keys.create_key(%{name: "policy-#{unique()}"})
    %{key: key}
  end

  describe "dangling default" do
    test "a unit whose default names no configured intent flags" do
      {:ok, unit} = Org.create_unit(%{name: "Nowhere", default_intent: "ixway/nope"})

      assert [finding] = findings(nil)
      assert finding =~ "unit #{unit.path} carries default_intent ixway/nope"
      assert finding =~ "names no configured intent"
    end

    test "an overriding unit's dangling default says so" do
      {:ok, unit} =
        Org.create_unit(%{
          name: "Overriding Nowhere",
          default_intent: "ixway/nope",
          default_intent_override: true
        })

      assert [finding] = findings(nil)
      # Listed the same way as a plain one — and worse, because it reaches
      # keys that carry a working default of their own.
      assert finding =~ "unit #{unit.path} carries default_intent ixway/nope"
      assert finding =~ "It is an override"
      assert finding =~ "ADR-0090 decision 2"
    end

    test "a plain dangling default says nothing about an override" do
      {:ok, _unit} = Org.create_unit(%{name: "Plain Nowhere", default_intent: "ixway/nope"})

      assert [finding] = findings(nil)
      refute finding =~ "override"
    end

    test "a unit naming a configured intent is clean" do
      {:ok, _unit} = Org.create_unit(%{name: "Somewhere", default_intent: "ixway/auto"})

      assert findings(nil) == []
    end

    test "a principal's dangling default flags and a configured one does not" do
      {:ok, _ann} =
        Org.create_principal(%{
          kind: "human",
          display_name: "Ann Dangling",
          default_intent: "ixway/nope"
        })

      {:ok, _bo} =
        Org.create_principal(%{
          kind: "human",
          display_name: "Bo Fine",
          default_intent: "ixway/auto"
        })

      assert [finding] = findings(nil)
      assert finding =~ "principal Ann Dangling carries default_intent ixway/nope"
      refute finding =~ "Bo Fine"
    end

    test "a key's dangling default flags and a configured one does not", %{key: key} do
      {:ok, dangling, _token} =
        Keys.create_key(%{name: "policy-dangling-#{unique()}", default_intent: "ixway/nope"})

      {:ok, _fine, _token} =
        Keys.create_key(%{name: "policy-fine-#{unique()}", default_intent: "ixway/auto"})

      assert [finding] = findings(nil)
      assert finding =~ "key #{dangling.name} carries default_intent ixway/nope"
      refute finding =~ key.name
    end

    test "a retired principal, a retired unit and a revoked key contribute nothing" do
      # ADR-0086 decision 3: a retired principal or unit contributes no
      # default, and a revoked key has no entry. A finding against one would
      # be an operator chasing a policy that cannot apply.
      {:ok, unit} = Org.create_unit(%{name: "Sunset", default_intent: "ixway/nope"})
      {:ok, _} = Org.update_unit(unit.id, %{status: "retired"})

      {:ok, person} =
        Org.create_principal(%{
          kind: "human",
          display_name: "Gone",
          default_intent: "ixway/nope"
        })

      {:ok, _} = Org.update_principal(person.id, %{status: "retired"})

      {:ok, revoked, _token} =
        Keys.create_key(%{name: "policy-revoked-#{unique()}", default_intent: "ixway/nope"})

      {:ok, _} = Keys.revoke_key(revoked.name)

      assert findings(nil) == []
    end
  end

  describe "policy provenance disagreement" do
    test "a principal bound to the key at requested_at is no finding", ctx do
      person = principal("Bound Betty")
      bind(person, ctx.key, ago(3600))
      seed_request(ctx.key, principal_policy(person), at: ago(300))

      assert findings(nil) == []
    end

    test "a binding released before requested_at is a finding", ctx do
      person = principal("Released Ruth")
      {:ok, binding} = bind(person, ctx.key, ago(3600))
      {:ok, _} = Org.release_identity(binding.id, ago(600))

      first = seed_request(ctx.key, principal_policy(person), at: ago(300))

      assert [finding] = findings(nil)
      assert finding =~ "principal #{person.id} (key #{ctx.key.id})"
      assert finding =~ "routed 1 request(s) through a policy the org model did not hold then"
      assert finding =~ "the recorded principal was not bound to that key at the time"
      assert finding =~ "first request #{first}"
      assert finding =~ "sweep bound working"
    end

    test "a binding that had not begun by requested_at is a finding", ctx do
      person = principal("Early Ed")
      bind(person, ctx.key, ago(60))

      seed_request(ctx.key, principal_policy(person), at: ago(300))

      assert [finding] = findings(nil)
      assert finding =~ "was not bound to that key at the time"
    end

    test "a membership in the recorded unit's child is no finding", ctx do
      # The recorded path is the unit whose *default* applied — an ancestor of
      # the unit the principal actually sits in, because the default is
      # inherited down the tree (decision 1).
      person = principal("Deep Dana")
      bind(person, ctx.key, ago(3600))
      {:ok, eng} = Org.create_unit(%{name: "Eng"})
      {:ok, platform} = Org.create_unit(%{name: "Platform", parent_id: eng.id})
      place(person, platform, ago(3600))

      assert platform.path == "/eng/platform"

      seed_request(ctx.key, unit_policy(person, eng), at: ago(300))

      assert findings(nil) == []
    end

    test "a membership in a sibling unit is a finding", ctx do
      person = principal("Sideways Sam")
      bind(person, ctx.key, ago(3600))
      {:ok, eng} = Org.create_unit(%{name: "Eng"})
      {:ok, legal} = Org.create_unit(%{name: "Legal"})
      place(person, legal, ago(3600))

      seed_request(ctx.key, unit_policy(person, eng), at: ago(300))

      assert [finding] = findings(nil)
      assert finding =~ "unit /eng (principal #{person.id}, key #{ctx.key.id})"
      assert finding =~ "no primary membership in that unit's subtree at the time"
    end

    test "a membership that ended before requested_at is a finding", ctx do
      person = principal("Moved Mo")
      bind(person, ctx.key, ago(3600))
      {:ok, eng} = Org.create_unit(%{name: "Eng"})
      {:ok, membership} = place(person, eng, ago(3600))
      {:ok, _} = Org.end_membership(membership.id, ago(600))

      seed_request(ctx.key, unit_policy(person, eng), at: ago(300))

      assert [finding] = findings(nil)
      assert finding =~ "no primary membership in that unit's subtree at the time"
    end

    test "a fail_open decision still carries its policy and is still checked", ctx do
      # Decision 5: `fail_open` records `resolved_via: explicit` *and* the
      # policy that declined to apply, so the level is read off the policy
      # map rather than off `resolved_via`.
      person = principal("Open Olive")

      seed_request(ctx.key, principal_policy(person),
        at: ago(300),
        resolved_via: "explicit",
        unknown_model: "fail_open"
      )

      assert [finding] = findings(nil)
      assert finding =~ "was not bound to that key at the time"
    end

    test "a key-level decision carries no policy and is out of scope", ctx do
      seed_request(ctx.key, nil, at: ago(300), resolved_via: "key_default_intent")

      assert findings(nil) == []
    end

    test "the since bound scopes the check", ctx do
      person = principal("Windowed Wren")
      seed_request(ctx.key, principal_policy(person), at: ago(300))

      assert findings(nil) != []
      assert findings(ago(-3600)) == []
    end
  end

  describe "attribution divergence" do
    test "a shared key used by another person is counted as a note", ctx do
      owner = principal("Key Owner")
      bind(owner, ctx.key, ago(3600))

      ann = principal("Ann Elsewhere")

      {:ok, _} =
        Org.claim_identity(%{
          principal_id: ann.id,
          kind: "asserted_user",
          value: "user-ann",
          valid_from: ago(3600)
        })

      seed_request(ctx.key, principal_policy(owner), at: ago(300))
      seed_request(ctx.key, principal_policy(owner), at: ago(200), asserted_user: "user-ann")

      assert [note] = notes(nil)
      assert note =~ "1 of 2 policy-routed requests attribute at read time to a different"
      assert note =~ "claim the key to align them"
    end

    test "no divergence still reports the share, and never as a finding", ctx do
      owner = principal("Sole User")
      bind(owner, ctx.key, ago(3600))

      seed_request(ctx.key, principal_policy(owner), at: ago(300))
      seed_request(ctx.key, principal_policy(owner), at: ago(200))

      assert [note] = notes(nil)
      assert note =~ "0 of 2 policy-routed requests"
      assert findings(nil) == []
    end

    test "an unattributed request is not somebody else", ctx do
      # Nobody is claiming it, so there is nothing for an operator to align.
      owner = principal("Unclaimed Ollie")

      seed_request(ctx.key, principal_policy(owner), at: ago(300))

      assert [note] = notes(nil)
      assert note =~ "0 of 1 policy-routed requests"
    end

    test "no policy-routed traffic emits no note at all", ctx do
      seed_request(ctx.key, nil, at: ago(300), resolved_via: "key_default_intent")

      assert notes(nil) == []
    end
  end

  describe "override displacement (ADR-0090 decision 4)" do
    test "the note counts the displacements and names the level and subject", ctx do
      person = principal("Displaced Dana")
      {:ok, unit} = Org.create_unit(%{name: "Cascade"})
      bind(person, ctx.key, ago(3600))
      place(person, unit, ago(3600))

      seed_request(ctx.key, displacing(unit_policy(person, unit)), at: ago(300))
      seed_request(ctx.key, displacing(unit_policy(person, unit)), at: ago(200))
      seed_request(ctx.key, displacing(principal_policy(person)), at: ago(100))

      assert [note] = displacement_notes(nil)
      assert note =~ "an org default overrode the key's own on 3 request(s)"
      assert note =~ "unit #{unit.path}: 2"
      assert note =~ "principal #{person.id}: 1"
    end

    test "an override that displaced nothing is not counted", ctx do
      person = principal("Undisplaced Uma")
      bind(person, ctx.key, ago(3600))

      # `override: true` with no `displaced`: the key carried no default of
      # its own, so the override changed which policy applied for nobody.
      policy = Map.put(principal_policy(person), "override", true)
      seed_request(ctx.key, policy, at: ago(300))

      assert displacement_notes(nil) == []
    end

    test "an ordinary policy-routed request is not counted", ctx do
      person = principal("Plain Pat")
      bind(person, ctx.key, ago(3600))

      seed_request(ctx.key, principal_policy(person), at: ago(300))

      assert displacement_notes(nil) == []
    end

    test "the since bound scopes the note", ctx do
      person = principal("Windowed Winnie")
      bind(person, ctx.key, ago(3600))

      seed_request(ctx.key, displacing(principal_policy(person)), at: ago(300))

      assert displacement_notes(nil) != []
      assert displacement_notes(ago(-3600)) == []
    end
  end

  describe "the project level (ADR-0250)" do
    test "a project's dangling default flags, and a configured one does not" do
      {:ok, project} =
        Ixway.Execution.create_project(%{slug: "audit-#{unique()}", name: "Audit project"})

      {:ok, _} = Repo.update(Ecto.Changeset.change(project, default_intent: "ixway/nope"))
      assert [finding] = findings(nil)
      assert finding =~ "project #{project.slug} carries default_intent ixway/nope"

      Repo.update!(Ecto.Changeset.change(Repo.reload!(project), default_intent: "ixway/auto"))
      assert findings(nil) == []
    end

    test "a project-level decision naming another project is a finding", ctx do
      policy = %{
        "level" => "project",
        "principal_id" => nil,
        "unit_id" => nil,
        "unit_path" => nil,
        "project_id" => ctx.key.project_id
      }

      seed_request(ctx.key, policy, at: ago(60), project_id: ctx.key.project_id)
      assert findings(nil) == []

      seed_request(ctx.key, %{policy | "project_id" => Ecto.UUID.generate()},
        at: ago(60),
        project_id: ctx.key.project_id
      )

      assert [finding] = findings(nil)
      assert finding =~ "which is not the key's project"
    end
  end

  test "the audit task lists both checks" do
    labels = Enum.map(Ixway.Audit.findings(), &elem(&1, 0))

    assert "routing policy integrity" in labels
    assert "default intent downgrade" in labels
    refute "key default downgrade" in labels
  end

  ## Fixtures

  defp findings(since) do
    Audit.routing_policy_findings(since) |> Enum.reject(&match?({:note, _}, &1))
  end

  defp notes(since) do
    for {:note, text} <- Audit.routing_policy_findings(since), do: text
  end

  # One configured intent, so a `default_intent` naming it resolves and one
  # naming anything else does not. `Registry.reload/0` on the way out puts
  # the configured topology back.
  defp configure_intent(_context) do
    original = Application.fetch_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "policy-local",
          dialect: :openai_chat,
          base_url: "http://127.0.0.1:11434",
          engine: :ollama,
          models: ["llama-3-8b"],
          priority: 10
        }
      ],
      intents: [
        %{
          name: "ixway/auto",
          capability: :standard,
          targets: [%{backend: "policy-local", model: "llama-3-8b"}]
        }
      ]
    )

    :ok = Registry.reload()

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:ixway, Ixway.Gateway, value)
        :error -> Application.delete_env(:ixway, Ixway.Gateway)
      end

      :ok = Registry.reload()
    end)

    :ok
  end

  defp principal(name) do
    {:ok, person} = Org.create_principal(%{kind: "human", display_name: name})
    person
  end

  defp bind(person, key, from) do
    Org.claim_identity(%{
      principal_id: person.id,
      kind: "virtual_key",
      value: key.id,
      source: "manual",
      valid_from: from
    })
  end

  defp place(person, unit, from) do
    Org.create_membership(%{
      principal_id: person.id,
      org_unit_id: unit.id,
      valid_from: from,
      primary: true
    })
  end

  # ADR-0086 decision 5's `policy` map: ids and a path, never a display name.
  defp principal_policy(person),
    do: %{
      "level" => "principal",
      "principal_id" => person.id,
      "unit_id" => nil,
      "unit_path" => nil
    }

  defp unit_policy(person, unit),
    do: %{
      "level" => "unit",
      "principal_id" => person.id,
      "unit_id" => unit.id,
      "unit_path" => unit.path
    }

  # ADR-0090 decision 4's markers, as the plug writes them.
  defp displacing(policy),
    do:
      policy
      |> Map.put("override", true)
      |> Map.put("displaced", %{"level" => "key_default", "intent" => "ixway/auto"})

  defp displacement_notes(since) do
    for text <- notes(since), text =~ "overrode the key's own", do: text
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  defp unique, do: System.unique_integer([:positive])

  # One settled request carrying a routing decision, stored the way settlement
  # stores it. Returns the id as a UUID string.
  defp seed_request(key, policy, attrs) do
    tag = unique()
    id = Ecto.UUID.generate()

    constraints =
      case {policy, Keyword.get(attrs, :unknown_model)} do
        {nil, nil} -> nil
        {nil, unknown} -> %{"unknown_model" => unknown}
        {policy, nil} -> %{"policy" => policy}
        {policy, unknown} -> %{"policy" => policy, "unknown_model" => unknown}
      end

    decision = %{
      "decision_id" => Ecto.UUID.generate(),
      "resolved_via" => Keyword.get(attrs, :resolved_via, resolved_via_for(policy)),
      "requested_model" => "policy-model",
      "intent" => "ixway/auto",
      "reason" => "declared_order",
      "constraints" => constraints,
      "selected" => %{"backend" => "policy-local", "model" => "llama-3-8b"}
    }

    project =
      case Keyword.fetch(attrs, :project_id) do
        {:ok, project_id} -> %{project_id: Ecto.UUID.dump!(project_id)}
        :error -> %{}
      end

    Repo.insert_all("gateway_requests", [
      Map.merge(project, %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "policy-#{tag}",
        session_source: "client_header",
        asserted_user: Keyword.get(attrs, :asserted_user),
        account_uuid: Keyword.get(attrs, :account_uuid),
        application_name: Keyword.get(attrs, :application),
        resolved_model: "llama-3-8b",
        status: "ok",
        requested_at: Keyword.fetch!(attrs, :at),
        usage: %{"input_tokens" => 100, "output_tokens" => 5},
        request_class: "main",
        in_thread: true,
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        routing_decision: decision,
        idempotency_key: :crypto.hash(:sha256, "policy-#{tag}"),
        chain_id: "policy-#{tag}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "policy-row-#{tag}"),
        hash_version: 1,
        first_block_hash: :crypto.hash(:sha256, "policy-block-#{tag}"),
        inserted_at: DateTime.utc_now()
      })
    ])

    id
  end

  defp resolved_via_for(nil), do: "explicit"
  defp resolved_via_for(%{"level" => "project"}), do: "project_default_intent"
  defp resolved_via_for(%{"level" => "unit"}), do: "unit_default_intent"
  defp resolved_via_for(_policy), do: "principal_default_intent"
end
