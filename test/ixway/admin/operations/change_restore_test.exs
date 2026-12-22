defmodule Ixway.Admin.Operations.ChangeRestoreTest do
  @moduledoc """
  `change.restore` (ADR-0281 tier table, "restore a change"): a plan
  restores a setting from its change log through the page Restore's own
  checked write, only for settings `setting.change` may change, and never
  the topology document, a credential or a non-setting change.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Changes, Commands}
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.{Operations, Plan, Plans}
  alias Ixway.Admin.Operations.ChangeRestore
  alias Ixway.MCP.{Context, Grant, Tokens}
  alias Ixway.Operator.{SettingChange, SettingPresentation, Settings, SettingsCache}

  @key "query.row_cap"

  setup do
    cached = :ets.lookup(SettingsCache.table(), @key)
    :ets.delete(SettingsCache.table(), @key)

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), @key)
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
    end)

    owner = user_fixture(%{role: "owner"})
    {:ok, _} = Settings.put(@key, 111, owner.id, "test")
    {:ok, _} = Settings.put(@key, 222, owner.id, "test")
    %{owner: owner, scope: Scope.for_user(owner), change: change_to(@key, 222)}
  end

  test "is a registered Tier 2 operation" do
    assert ChangeRestore.kind() == "change.restore"
    assert ChangeRestore.tier() == 2
    assert {:ok, ChangeRestore} = Operations.fetch("change.restore")
    refute Operations.project_bound?("change.restore")
  end

  describe "cast/1" do
    test "takes a change id and a side, undoing by default", ctx do
      id = ctx.change.id

      assert ChangeRestore.cast(%{"change_id" => id}) ==
               {:ok, %{"change_id" => id, "to" => "before"}}

      assert ChangeRestore.cast(%{"change_id" => String.upcase(id), "to" => "after"}) ==
               {:ok, %{"change_id" => id, "to" => "after"}}

      assert {:error, "\"to\" must be \"before\" or \"after\"."} =
               ChangeRestore.cast(%{"change_id" => id, "to" => "sideways"})

      assert {:error, message} = ChangeRestore.cast(%{"change_id" => "nope"})
      assert message =~ "recent_changes"

      assert {:error, "Unknown arguments: key."} =
               ChangeRestore.cast(%{"change_id" => id, "key" => @key})

      assert {:error, _} = ChangeRestore.cast(%{})
    end
  end

  describe "permitted?/2 and may_plan?/1" do
    test "follow the setting's Configure area, without assurance", ctx do
      params = %{"change_id" => ctx.change.id, "to" => "before"}

      for role <- ~w(owner operator) do
        assert ChangeRestore.permitted?(unassured(role), params), role
        assert ChangeRestore.may_plan?(unassured(role)), role
      end

      for role <- ~w(member analyst) do
        refute ChangeRestore.permitted?(unassured(role), params), role
        refute ChangeRestore.may_plan?(unassured(role)), role
      end
    end
  end

  describe "describe/2" do
    test "shows the current and restored values and where the value came from", ctx do
      revision = Settings.revision(@key)

      assert {:ok, row} =
               ChangeRestore.describe(ctx.scope, %{"change_id" => ctx.change.id, "to" => "before"})

      assert row.label == "Restore a setting"
      assert row.target =~ @key
      assert row.before == "222"
      assert row.after == "111"
      assert row.fence == revision
      assert row.egress == []

      assert List.last(row.consequences) ==
               "Restores the value from before the change of " <>
                 Calendar.strftime(ctx.change.inserted_at, "%Y-%m-%d %H:%M UTC") <>
                 " (changed by you through test)."

      assert {:ok, row} =
               ChangeRestore.describe(owner_scope(), %{
                 "change_id" => ctx.change.id,
                 "to" => "after"
               })

      assert row.after == "222"
      assert List.last(row.consequences) =~ "Restores the value set at"
      assert List.last(row.consequences) =~ "changed by a person through test"
    end

    test "a change that replaced nothing restores the default, with the review's consequences" do
      {:ok, _} = Settings.put("semantic_cache.enabled", true, nil, "test")
      on_exit(fn -> SettingsCache.delete("semantic_cache.enabled") end)
      change = change_to("semantic_cache.enabled", true)

      assert {:ok, row} =
               ChangeRestore.describe(owner_scope(), %{"change_id" => change.id, "to" => "before"})

      assert row.before == "on"
      assert row.after == "default"
      [consequence, provenance] = row.consequences
      assert consequence == SettingPresentation.consequence("semantic_cache.enabled", :reset)
      assert provenance =~ "changed by automation"
    end

    test "refuses the settings a plan may not change, with setting.change's words" do
      for key <-
            ~w(gateway.raw_capture security.require_mfa_for_authority_roles extract.api_key_secret
                   extract.base_url pricing.tariffs routing.profiles) do
        change = insert_change(key)

        assert {:error, message} =
                 ChangeRestore.describe(owner_scope(), %{
                   "change_id" => change.id,
                   "to" => "before"
                 })

        assert message == Ixway.Admin.Operations.SettingChange.refusal(key), key
      end
    end

    test "refuses the topology document as too broad for a plan" do
      change = insert_change("gateway.topology")

      assert {:error, message} =
               ChangeRestore.describe(owner_scope(), %{"change_id" => change.id, "to" => "before"})

      assert message =~ "restoring it is too broad for a plan"
    end

    test "refuses a configuration or credential change, and an unknown id" do
      change =
        Changes.record!(
          %{subject_type: "project", subject_id: "p1", action: "created", source: "test"},
          nil
        )

      assert ChangeRestore.describe(owner_scope(), %{"change_id" => change.id, "to" => "before"}) ==
               {:error, "Only setting changes can be restored by a plan."}

      assert ChangeRestore.describe(owner_scope(), %{
               "change_id" => Ecto.UUID.generate(),
               "to" => "before"
             }) == {:error, "No setting change has that id; take one from recent_changes."}
    end
  end

  describe "apply/3" do
    test "writes through the restore with source mcp, linked to the applying plan", ctx do
      params = %{"change_id" => ctx.change.id, "to" => "before"}
      {:ok, %{fence: fence}} = ChangeRestore.describe(ctx.scope, params)
      plan = plan_fixture(ctx.owner)

      assert {:ok, %{summary: summary}} =
               Commands.with_origin(%{plan_id: plan.id, token_id: plan.token_id}, fn ->
                 checked(ctx.scope, fn -> ChangeRestore.apply(ctx.scope, params, fence) end)
               end)

      assert summary =~ "restored to 111"
      assert Settings.value!(@key) == 111
      assert Settings.revision(@key) == fence + 1

      assert [restored] = Repo.all(from c in SettingChange, where: c.plan_id == ^plan.id)
      assert restored.source == "mcp"
      assert restored.setting_key == @key
      assert restored.new_value == %{"value" => 111}
      assert restored.changed_by_id == ctx.owner.id
    end

    test "is refused without fresh assurance, and when the setting changed since", ctx do
      params = %{"change_id" => ctx.change.id, "to" => "before"}
      {:ok, %{fence: fence}} = ChangeRestore.describe(ctx.scope, params)
      token_scope = %{ctx.scope | auth_session_id: nil}

      assert {:error, message} =
               checked(token_scope, fn -> ChangeRestore.apply(token_scope, params, fence) end)

      assert message =~ "sign-in"
      assert Settings.value!(@key) == 222

      {:ok, _} = Settings.put_checked(ctx.scope, @key, 333, fence)

      assert {:error, message} =
               checked(ctx.scope, fn -> ChangeRestore.apply(ctx.scope, params, fence) end)

      assert message =~ "changed after this plan was made"
      assert Settings.value!(@key) == 333
    end

    test "re-checks the exclusions", ctx do
      change = insert_change("gateway.topology")

      assert {:error, message} =
               checked(ctx.scope, fn ->
                 ChangeRestore.apply(
                   ctx.scope,
                   %{"change_id" => change.id, "to" => "before"},
                   Settings.revision("gateway.topology")
                 )
               end)

      assert message =~ "too broad"
    end
  end

  describe "in a plan" do
    test "a separately approved restore undoes a planned setting change", ctx do
      context = context(ctx.owner)

      assert {:ok, change_plan} =
               Plans.propose(context, "Raise the row cap", [
                 %{"kind" => "setting.change", "args" => %{"key" => @key, "value" => 777}}
               ])

      assert {:ok, _, []} = Plans.approve(ctx.scope, change_plan.id, change_plan.digest)
      assert Settings.value!(@key) == 777

      [planned] = Repo.all(from c in SettingChange, where: c.plan_id == ^change_plan.id)

      assert {:ok, restore_plan} =
               Plans.propose(context, "Undo the row cap", [
                 %{"kind" => "change.restore", "args" => %{"change_id" => planned.id}}
               ])

      assert restore_plan.tier == 2
      assert {:ok, _, []} = Plans.approve(ctx.scope, restore_plan.id, restore_plan.digest)
      assert Settings.value!(@key) == 222

      assert [restored] = Repo.all(from c in SettingChange, where: c.plan_id == ^restore_plan.id)
      assert restored.source == "mcp"
      assert restored.old_value == %{"value" => 777}
      assert restored.new_value == %{"value" => 222}
    end

    test "a token narrowed to some projects cannot plan it", ctx do
      context = context(ctx.owner, project_ids: [Ecto.UUID.generate()])

      assert {:error, message} =
               Plans.propose(context, "Undo", [
                 %{"kind" => "change.restore", "args" => %{"change_id" => ctx.change.id}}
               ])

      assert message =~ "organization-wide changes need a token for every project"
    end
  end

  defp owner_scope, do: user_fixture(%{role: "owner"}) |> Scope.for_user()

  defp unassured(role),
    do: %{Scope.for_user(user_fixture(%{role: role})) | auth_session_id: nil}

  defp checked(scope, fun), do: Commands.run(scope, fn _ -> true end, fun, fn -> :refused end)

  defp change_to(key, value) do
    Repo.one!(
      from c in SettingChange,
        where: c.setting_key == ^key and c.new_value == ^%{"value" => value}
    )
  end

  # A change-log row only: these settings' values are never written here.
  defp insert_change(key),
    do:
      Repo.insert!(%SettingChange{
        setting_key: key,
        old_value: nil,
        new_value: %{"value" => "x"},
        source: "test"
      })

  defp context(user, overrides \\ []) do
    scope = Scope.for_user(user)

    {:ok, token, _plaintext} =
      Tokens.create(scope, %{name: "Harness", scopes: ["self:read"], all_projects: true})

    %Context{
      scope: Access.scope(%{id: user.id}),
      grant:
        struct!(
          %Grant{
            token_id: token.id,
            user_id: user.id,
            name: token.name,
            scopes: MapSet.new([:admin_plan]),
            project_ids: :all,
            revision: token.revision,
            expires_at: token.expires_at
          },
          overrides
        ),
      now: DateTime.utc_now(),
      correlation_id: Ecto.UUID.generate(),
      client: %{"name" => "test-harness", "version" => "1"}
    }
  end

  defp plan_fixture(user) do
    {:ok, token, _plaintext} =
      Tokens.create(Scope.for_user(user), %{
        name: "plan",
        scopes: ["self:read"],
        all_projects: true
      })

    Repo.insert!(%Plan{
      user_id: user.id,
      token_id: token.id,
      token_revision: token.revision,
      title: "test plan",
      tier: 2,
      operations: [%{"kind" => "change.restore"}],
      digest: "digest",
      expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
    })
  end
end
