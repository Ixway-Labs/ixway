defmodule Ixway.Org.RoutingPolicyExplainTest do
  @moduledoc """
  "Why this key" (ADR-0249 decision 6) must say what the gateway does.

  One seeded tree covers every way a key's default is decided: a locked
  team beating the key's own default, an unlocked team, a person's default,
  the project level (ADR-0250 decision 4) in the default project and in two
  others, the organization reached from another project's tree, a dangling
  default on a team and on a key, a key bound to nobody, and a revoked key.
  For **every** key, `explain/1`'s effective answer is compared against
  `Ixway.Gateway.RoutingPolicy.default_for/1` over the key exactly as the
  gateway authenticates it, after the projection is installed — the
  request path's own read.

  `async: false`: it installs the node-global routing policy table and
  reloads the gateway registry.
  """

  use Ixway.DataCase, async: false

  import Ecto.Query

  alias Ixway.Admin
  alias Ixway.Execution
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Keys, Registry, RoutingPolicy}
  alias Ixway.Org
  alias Ixway.Org.{Principal, PrincipalIdentity}
  alias Ixway.Org.RoutingPolicy, as: Projection
  alias Ixway.Org.RoutingPolicy.Tree

  @profiles ~w(ixway/org ixway/local ixway/frontier ixway/project ixway/infra ixway/p-default ixway/p-locked)

  setup do
    original = Application.fetch_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "local-a",
          dialect: :openai_chat,
          base_url: "http://127.0.0.1:11434",
          engine: :ollama,
          models: ["llama-3-8b"]
        }
      ],
      intents:
        for name <- @profiles do
          %{
            name: name,
            capability: :standard,
            targets: [%{backend: "local-a", model: "llama-3-8b"}]
          }
        end
    )

    :ok = Registry.reload()
    RoutingPolicy.ensure_table()
    RoutingPolicy.reset()

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:ixway, Ixway.Gateway, value)
        :error -> Application.delete_env(:ixway, Ixway.Gateway)
      end

      :ok = Registry.reload()
      RoutingPolicy.reset()
    end)

    seed_tree()
  end

  describe "explain/1 agrees with the projected ETS answer" do
    test "for every key in the seeded tree", %{keys: keys} do
      assert Projection.warm() == :ok

      for {label, {key, token}} <- keys do
        assert {:ok, gateway_key} = Keys.authenticate(token), "#{label} did not authenticate"
        assert {:ok, explanation} = Projection.explain(key.id)

        assert explanation.effective == RoutingPolicy.default_for(gateway_key),
               "#{label}: explain says #{inspect(explanation.effective)}, the gateway " <>
                 "#{inspect(RoutingPolicy.default_for(gateway_key))}"
      end

      # And the revoked key, which the gateway never authenticates: no level
      # above it is projected, so only its own default could apply.
      assert {:ok, revoked} = Projection.explain(keys_revoked_id())
      assert revoked.effective == {:ok, own_default("ixway/frontier", keys_revoked_id())}
    end

    test "each case resolves the way the precedence says", %{keys: keys} do
      assert Projection.warm() == :ok

      expect = fn label, result, level ->
        {key, _token} = Map.fetch!(keys, label)
        assert {:ok, explanation} = Projection.explain(key.id)
        assert explanation.result == result, "#{label}: #{inspect(explanation.result)}"

        assert match?({:ok, %{level: ^level}}, explanation.effective) or
                 (level == nil and explanation.effective == :none),
               "#{label}: #{inspect(explanation.effective)}"

        explanation
      end

      locked = expect.(:locked_beats_key, {:profile, "ixway/local"}, :unit_default_intent)

      assert {:ok, %{policy: %{override: true, displaced: %{intent: "ixway/frontier"}}}} =
               locked.effective

      assert Enum.any?(locked.steps, &(Projection.step_text(&1) =~ "enforced default"))

      expect.(:team_default, {:profile, "ixway/infra"}, :unit_default_intent)
      expect.(:person_default, {:profile, "ixway/frontier"}, :principal_default_intent)
      expect.(:project_default, {:profile, "ixway/project"}, :project_default_intent)
      expect.(:key_own, {:profile, "ixway/frontier"}, :key_default_intent)

      dangling_team = expect.(:dangling_team, {:dangling, "ixway/old"}, :unit_default_intent)
      assert Enum.any?(dangling_team.levels, &(&1.level == :team and &1.dangling))

      dangling_key = expect.(:dangling_key, {:dangling, "ixway/typo"}, :key_default_intent)
      assert Enum.any?(dangling_key.levels, &(&1.level == :key and &1.dangling))

      unbound = expect.(:unbound, {:profile, "ixway/project"}, :project_default_intent)
      assert Enum.any?(unbound.steps, &(Projection.step_text(&1) =~ "No person is bound"))

      expect.(:other_project, {:profile, "ixway/p-default"}, :project_default_intent)
      expect.(:other_project_locked, {:profile, "ixway/p-locked"}, :unit_default_intent)
      expect.(:third_project_org, {:profile, "ixway/org"}, :unit_default_intent)
    end

    test "a profile the key may not use is named as refused", %{keys: keys} do
      {key, _token} = Map.fetch!(keys, :team_default)
      {:ok, _key} = Keys.update_key(key.name, %{allowed_intents: ["ixway/org"]})
      assert Projection.warm() == :ok

      assert {:ok, explanation} = Projection.explain(key.id)
      assert explanation.result == {:profile, "ixway/infra"}
      assert explanation.allowed == false
      assert Enum.any?(explanation.steps, &(Projection.step_text(&1) =~ "not allowed"))
    end

    test "an unknown key is not found" do
      assert Projection.explain(Ecto.UUID.generate()) == {:error, :not_found}
      assert Projection.explain("not-a-uuid") == {:error, :not_found}
    end
  end

  describe "the tree" do
    test "every key row is that key's explained answer", %{keys: keys} do
      rows = Tree.rows()

      for {label, {key, _token}} <- keys do
        assert %{effective: effective} = Enum.find(rows, &(&1.kind == :key and &1.id == key.id)),
               "#{label} is missing from the tree"

        assert {:ok, %{result: ^effective}} = Projection.explain(key.id)
      end
    end

    test "marks a dangling default on the row that set it, and a locked one", ctx do
      rows = Tree.rows()

      assert %{dangling: true, own: "ixway/old", effective: {:dangling, "ixway/old"}} =
               Enum.find(rows, &(&1.kind == :team and &1.id == ctx.research.id))

      assert %{locked: true, own: "ixway/local", effective: {:profile, "ixway/local"}} =
               Enum.find(rows, &(&1.kind == :team and &1.id == ctx.platform.id))

      # A team with nothing of its own inherits: the default project's.
      assert %{own: nil, effective: {:profile, "ixway/project"}} =
               Enum.find(rows, &(&1.kind == :team and &1.id == ctx.engineering.id))

      assert %{kind: :organization, own: "ixway/org"} = hd(rows)
    end

    test "who reaches a profile", ctx do
      assert Projection.warm() == :ok
      reach = Tree.reach(Tree.rows(), "ixway/frontier")
      {person_key, _token} = ctx.keys.person_default
      {own_key, _token} = ctx.keys.key_own

      assert reach.exists
      assert Enum.sort(Enum.map(reach.keys, & &1.id)) == Enum.sort([person_key.id, own_key.id])
      assert Enum.map(reach.people, & &1.id) == [ctx.person.id]
      # No key in the tree carries an allowlist, so every active one may name it.
      assert reach.nameable == map_size(ctx.keys)
    end

    test "a key whose person sits on the organization root has its row", ctx do
      {key, _token} = key!(%{}, ctx.root)
      rows = Tree.rows()

      assert %{effective: effective} = Enum.find(rows, &(&1.kind == :key and &1.id == key.id))
      assert {:ok, %{result: ^effective}} = Projection.explain(key.id)
    end

    test "grouped by policy, every key is in exactly the policy its answer names", ctx do
      rows = Tree.rows()
      policies = Tree.policies(rows, @profiles)
      key_rows = for %{kind: :key} = row <- rows, do: row

      assert policies |> Enum.flat_map(& &1.keys) |> Enum.map(& &1.id) |> Enum.sort() ==
               key_rows |> Enum.map(& &1.id) |> Enum.sort()

      for %{keys: keys, result: result} <- policies,
          key <- keys,
          do: assert(key.effective == result)

      # Each profile's keys are the ones "who reaches" names.
      for name <- @profiles do
        policy = Enum.find(policies, &(&1.name == name))

        assert Enum.map(policy.keys, & &1.id) == Enum.map(Tree.reach(rows, name).keys, & &1.id)
      end

      # A missing profile a level names is its own policy, set on that level.
      assert %{result: {:dangling, "ixway/old"}, levels: levels} =
               Enum.find(policies, &(&1.name == "ixway/old"))

      assert ctx.research.id in Enum.map(levels, & &1.id)

      # Keys no level reaches are grouped last, under no name.
      if Enum.any?(key_rows, &(&1.effective == :requested_model)),
        do: assert(%{name: nil, result: :requested_model} = List.last(policies))

      # A key's own default an enforced level beats is counted, not lost.
      for %{name: name, result: result, key_defaults: defaults, overridden: overridden} <-
            policies,
          is_binary(name) do
        own = Enum.filter(key_rows, &(&1.own == name))
        assert defaults == length(own)
        assert overridden == Enum.count(own, &(&1.effective != result))
      end

      assert Enum.sum(Enum.map(policies, & &1.overridden)) > 0
    end
  end

  ## The seeded tree

  defp seed_tree do
    {:ok, root} = Org.create_unit(%{name: "Acme", default_intent: "ixway/org"})

    {:ok, platform} =
      Org.create_unit(%{
        name: "Platform",
        parent_id: root.id,
        default_intent: "ixway/local",
        default_intent_override: true
      })

    {:ok, research} =
      Org.create_unit(%{name: "Research", parent_id: root.id, default_intent: "ixway/old"})

    {:ok, engineering} = Org.create_unit(%{name: "Engineering", parent_id: root.id})

    {:ok, infra} =
      Org.create_unit(%{name: "Infra", parent_id: engineering.id, default_intent: "ixway/infra"})

    Repo.update!(
      Ecto.Changeset.change(Repo.get!(Project, Project.default_id()),
        default_intent: "ixway/project"
      )
    )

    locked = key!(%{default_intent: "ixway/frontier"}, platform)
    team = key!(%{}, infra)
    project_default = key!(%{}, engineering)
    dangling_team = key!(%{}, research)
    dangling_key = key!(%{default_intent: "ixway/typo"}, infra)
    key_own = key!(%{default_intent: "ixway/frontier"}, engineering)

    {person_key, _token} = person = key!(%{}, nil)

    {:ok, human} =
      Org.create_principal(%{
        kind: "human",
        display_name: "dana",
        default_intent: "ixway/frontier"
      })

    rebind!(person_key.id, human)

    {:ok, _membership} =
      Org.create_membership(%{principal_id: human.id, org_unit_id: engineering.id})

    {unbound_key, _token} = unbound = key!(%{}, nil)
    retire_binding!(unbound_key.id)

    {other, other_team, other_locked} = other_project()
    other_key = key!(%{project_id: other.id}, other_team)
    other_locked_key = key!(%{project_id: other.id}, other_locked)

    {third, third_team} = third_project()
    third_key = key!(%{project_id: third.id}, third_team)

    {revoked, _token} = key!(%{default_intent: "ixway/frontier"}, platform)
    {:ok, _revoked} = Keys.revoke_key(revoked.name)
    Process.put(:revoked_id, revoked.id)

    %{
      root: root,
      platform: platform,
      research: research,
      engineering: engineering,
      person: human,
      keys: %{
        locked_beats_key: locked,
        team_default: team,
        project_default: project_default,
        dangling_team: dangling_team,
        dangling_key: dangling_key,
        key_own: key_own,
        person_default: person,
        unbound: unbound,
        other_project: other_key,
        other_project_locked: other_locked_key,
        third_project_org: third_key
      }
    }
  end

  defp keys_revoked_id, do: Process.get(:revoked_id)

  defp own_default(intent, id),
    do: %{level: :key_default_intent, intent: intent, subject_id: id, policy: nil}

  # A project with its own default, and a team in its own tree that locks
  # another.
  defp other_project do
    project = project!(default_intent: "ixway/p-default")
    {:ok, team} = Org.create_unit(%{name: "Support", project_id: project.id})

    {:ok, locked} =
      Org.create_unit(%{
        name: "Escalations",
        project_id: project.id,
        default_intent: "ixway/p-locked",
        default_intent_override: true
      })

    {project, team, locked}
  end

  # A project with no default: its keys reach the organization through a
  # team of their own tree.
  defp third_project do
    project = project!([])
    {:ok, team} = Org.create_unit(%{name: "Agents", project_id: project.id})
    {project, team}
  end

  defp project!(changes) do
    {:ok, project} =
      Execution.create_project(%{
        slug: "explain-#{System.unique_integer([:positive])}",
        name: "Explain #{System.unique_integer([:positive])}"
      })

    Repo.update!(Ecto.Changeset.change(project, changes))
  end

  defp key!(attrs, unit) do
    attrs = Map.put(attrs, :name, "explain-#{System.unique_integer([:positive])}")
    {:ok, key, token} = Admin.create_key(attrs)

    if unit do
      {:ok, _membership} =
        Org.create_membership(%{principal_id: key_principal!(key.id).id, org_unit_id: unit.id})
    end

    {key, token}
  end

  defp key_principal!(key_id) do
    identity =
      Repo.one!(
        from i in PrincipalIdentity,
          where: i.kind == "virtual_key" and i.value == ^key_id and is_nil(i.valid_until)
      )

    Repo.get!(Principal, identity.principal_id)
  end

  defp rebind!(key_id, principal) do
    retire_binding!(key_id)

    {:ok, _identity} =
      Org.claim_identity(%{principal_id: principal.id, kind: "virtual_key", value: key_id})
  end

  defp retire_binding!(key_id) do
    Repo.update_all(
      from(i in PrincipalIdentity,
        where: i.kind == "virtual_key" and i.value == ^key_id and is_nil(i.valid_until)
      ),
      set: [valid_until: DateTime.utc_now()]
    )
  end
end
