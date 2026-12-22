defmodule IxwayWeb.CodexPolicySyncTest do
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias Ixway.Codex.{Account, Accounts, Event}
  alias Ixway.CodexAccountFixture
  alias Ixway.Gateway.{Backend, Keys, ModelCatalog, Registry}
  alias Ixway.Gateway.CodexAccounts, as: Cache
  alias Ixway.Operator.{Connections, Setting, Settings, SettingsCache}
  alias Ixway.Repo

  setup :register_and_log_in_user

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    :ets.delete(SettingsCache.table(), "gateway.topology")
    Registry.reload()

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, key, _} = Keys.create_key(%{name: "policy-sync-consumer"})

    {:ok, account} =
      Accounts.import(
        CodexAccountFixture.attrs(
          Ecto.UUID.generate(),
          key.id,
          System.system_time(:second) + 3600
        )
      )

    %{account: account, key: key, backend_id: "codex-" <> account.id}
  end

  test "saving the account form publishes added models to the routing picker", ctx do
    backend = Map.merge(Accounts.backend(ctx.account), %{"priority" => 7, "max_parallel" => 3})
    assert {:ok, _} = Connections.attach_backend(backend, ctx.user.id)
    {:ok, view, _} = live(ctx.conn, ~p"/configure/providers")

    view
    |> form("#codex-policy-#{ctx.account.id}", account: %{extra_models: "gpt-new"})
    |> render_submit()

    assert render(view) =~ "models are now synchronized"
    assert ctx.backend_id in ModelCatalog.models_by_backend()["gpt-new"]
    assert "gpt-new" in Repo.get!(Account, ctx.account.id).policy["models"]
    stored = hd(Settings.value!("gateway.topology")["backends"])
    assert stored["priority"] == 7
    assert stored["max_parallel"] == 3

    {:ok, traffic, _} = live(ctx.conn, ~p"/configure/routing?profile=new")
    assert render(traffic) =~ "#{ctx.backend_id} / gpt-new"
  end

  test "re-saving repairs stale topology and removing a model removes it from discovery", ctx do
    assert {:ok, _} = Connections.attach_backend(Accounts.backend(ctx.account), ctx.user.id)
    policy = Map.put(ctx.account.policy, "models", ["gpt-test", "gpt-new"])

    Repo.get!(Account, ctx.account.id)
    |> Ecto.Changeset.change(policy: policy)
    |> Repo.update!()

    assert {:ok, _} = Accounts.update_policy(ctx.account.id, policy, ctx.user.id)
    assert ctx.backend_id in ModelCatalog.models_by_backend()["gpt-new"]
    assert {:ok, _} = Accounts.update_policy(ctx.account.id, ctx.account.policy, ctx.user.id)
    refute Map.has_key?(ModelCatalog.models_by_backend(), "gpt-new")
    assert {:ok, backend} = Registry.backend(ctx.backend_id)
    assert Backend.served_models(backend) == ["gpt-test"]
  end

  test "saving an unattached account does not create a route", ctx do
    policy = Map.put(ctx.account.policy, "models", ["gpt-new"])
    assert {:ok, _} = Accounts.update_policy(ctx.account.id, policy, ctx.user.id)
    assert Registry.backends() == []
    assert Repo.get(Setting, "gateway.topology") == nil
  end

  test "ordinary policy saves preserve an independent usage pool unless explicitly changed",
       ctx do
    independent = Map.put(ctx.account.policy, "pool_id", "independent")
    assert {:ok, _} = Accounts.update_policy(ctx.account.id, independent, ctx.user.id)
    ordinary = Map.delete(ctx.account.policy, "pool_id")
    assert {:ok, saved} = Accounts.update_policy(ctx.account.id, ordinary, ctx.user.id)
    assert saved.policy["pool_id"] == "independent"

    assert {:ok, reset} =
             Accounts.update_policy(
               ctx.account.id,
               Map.put(ordinary, "pool_id", "default"),
               ctx.user.id
             )

    assert reset.policy["pool_id"] == "default"
  end

  test "an enclosing rollback publishes neither policy nor backend models", ctx do
    assert {:ok, _} = Connections.attach_backend(Accounts.backend(ctx.account), ctx.user.id)
    policy = Map.put(ctx.account.policy, "models", ["gpt-new"])

    assert {:error, :cancelled} =
             Repo.transaction(fn ->
               assert {:ok, _} = Accounts.update_policy(ctx.account.id, policy, ctx.user.id)
               refute Map.has_key?(ModelCatalog.models_by_backend(), "gpt-new")
               Repo.rollback(:cancelled)
             end)

    assert Repo.get!(Account, ctx.account.id).policy == ctx.account.policy

    assert hd(Repo.get!(Setting, "gateway.topology").value["value"]["backends"])["models"] ==
             ["gpt-test"]

    assert Cache.get(ctx.account.id).policy == ctx.account.policy
    refute Map.has_key?(ModelCatalog.models_by_backend(), "gpt-new")
  end

  test "a topology validation failure rolls back the account and its audit event", ctx do
    assert {:ok, _} = Connections.attach_backend(Accounts.backend(ctx.account), ctx.user.id)
    setting = Repo.get!(Setting, "gateway.topology")

    invalid =
      put_in(setting.value, ["value", "backends"], [
        Map.put(Accounts.backend(ctx.account), "auth", "client_passthrough")
      ])

    setting |> Ecto.Changeset.change(value: invalid) |> Repo.update!()
    before = Repo.get!(Account, ctx.account.id)
    event_count = Repo.aggregate(Event, :count)
    policy = Map.put(ctx.account.policy, "models", ["gpt-new"])

    assert {:error, {:backend_sync_failed, _}} =
             Accounts.update_policy(ctx.account.id, policy, ctx.user.id)

    assert Repo.get!(Account, ctx.account.id) == before
    assert Repo.aggregate(Event, :count) == event_count
    assert Repo.get!(Setting, "gateway.topology").value == invalid
    assert Cache.get(ctx.account.id).policy == ctx.account.policy
    refute Map.has_key?(ModelCatalog.models_by_backend(), "gpt-new")
  end
end
