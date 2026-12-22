defmodule Ixway.Operator.BaselineDeclarationTest do
  # The baseline's interim write path: one field of the topology, under the
  # pricing capability, fenced on the field, and leaving the same trail as any
  # topology write.
  use Ixway.DataCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Ixway.OIDCFixtures

  alias Ixway.Accounts
  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.Registry
  alias Ixway.Operator.{BaselineDeclaration, SettingChange, Settings, SettingsCache}
  alias IxwayWeb.Configure.ChangeLog

  @route %{"backend" => "bd-cloud", "model" => "bd-sonnet"}

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "bd-cloud",
          engine: :cloud,
          dialect: :anthropic,
          base_url: "https://cloud.example",
          auth: :none,
          models: ["bd-sonnet", "bd-opus"]
        }
      ],
      aliases: [],
      intents: [],
      baseline: nil
    )

    Registry.reload()

    on_exit(fn ->
      SettingsCache.delete("gateway.topology")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  defp scope(role) do
    user = user_fixture(%{role: role})
    token = Accounts.generate_user_session_token(user)
    {user, _} = Accounts.get_user_by_session_token(token)
    Scope.for_user(user)
  end

  test "Finance declares a baseline, and it is a topology change like any other" do
    scope = scope("finance")
    revision = Settings.revision("gateway.topology")

    assert {:ok, _setting} = BaselineDeclaration.put_field(scope, "route", @route, nil)

    assert Settings.revision("gateway.topology") == revision + 1
    assert %{"route" => @route} = BaselineDeclaration.current()
    assert %{model: "bd-sonnet", backend: "bd-cloud"} = Registry.baseline()

    # Started when it was saved.
    assert DateTime.diff(DateTime.utc_now(), Registry.baseline().effective_from) in 0..5

    # History and Restore read this row.
    assert [change] =
             Repo.all(from c in SettingChange, where: c.setting_key == "gateway.topology")

    assert change.changed_by_id == scope.user.id
    assert change.source == "settings_live"
    assert change.new_value["value"]["baseline"]["backend"] == "bd-cloud"
    assert change.old_value == nil

    # The topology row's History drawer lists it.
    assert [%{id: id}] =
             ChangeLog.recent_by_key(5, ["gateway.topology"])[
               "gateway.topology"
             ]

    assert id == change.id
  end

  test "fields staged in one review commit in turn, and only the baseline changes" do
    scope = scope("owner")
    {:ok, _} = BaselineDeclaration.put_field(scope, "route", @route, nil)
    before = Settings.value!("gateway.topology")

    # As a review commits them: one checked command, publishing at its commit.
    {:ok, _} =
      Ixway.Commands.run(
        scope,
        fn _current -> true end,
        fn ->
          {:ok, _} = BaselineDeclaration.put_field(scope, "ref", "MSA-2026-114", nil)
          BaselineDeclaration.put_field(scope, "monthly_cap_usd", "40000.00", nil)
        end,
        fn -> :refused end
      )

    assert %{"ref" => "MSA-2026-114", "monthly_cap_usd" => "40000.00"} =
             BaselineDeclaration.current()

    after_ = Settings.value!("gateway.topology")
    assert Map.delete(after_, "baseline") == Map.delete(before, "baseline")
  end

  test "a field changed after it was staged is refused as stale" do
    scope = scope("owner")
    {:ok, _} = BaselineDeclaration.put_field(scope, "route", @route, nil)

    assert {:error, :stale_revision} =
             BaselineDeclaration.put_field(
               scope,
               "route",
               %{"backend" => "bd-cloud", "model" => "bd-opus"},
               nil
             )

    assert %{"route" => @route} = BaselineDeclaration.current()
  end

  test "a role without the pricing capability is refused" do
    for role <- ~w(analyst member) do
      assert {:error, :forbidden} =
               BaselineDeclaration.put_field(scope(role), "route", @route, nil)
    end

    assert BaselineDeclaration.current()["route"] == nil
  end

  test "a reference needs a declared baseline, and a provider must be configured" do
    scope = scope("owner")
    assert {:error, :no_baseline} = BaselineDeclaration.put_field(scope, "ref", "MSA-1", nil)

    assert {:error, message} =
             BaselineDeclaration.put_field(
               scope,
               "route",
               %{"backend" => "absent", "model" => "bd-sonnet"},
               nil
             )

    assert message =~ "baseline backend"
  end

  # The topology's `baseline` field is customer-owned, so a managed
  # customer writes it through the same checks, while a scope that cannot
  # assert the pricing capability is still refused.
  test "a managed installation allows a checked baseline write" do
    assert Ixway.ManagedPolicy.Gateway.topology_field_owner("baseline") == :customer

    {_fixture, _user, binding} = external_user_fixture()
    {_token, authenticated} = external_session_fixture(binding)
    owner = Scope.for_user(authenticated)
    # The owner's account with its session and permissions stripped: what a
    # forged event carries when it claims a write it cannot assert.
    forged = %{owner | auth_session_id: nil, permissions: MapSet.new()}

    assert {:error, :forbidden} = BaselineDeclaration.put_field(forged, "route", @route, nil)
    assert BaselineDeclaration.current()["route"] == nil

    assert {:ok, _setting} = BaselineDeclaration.put_field(owner, "route", @route, nil)
    assert %{"route" => @route} = BaselineDeclaration.current()
  end
end
