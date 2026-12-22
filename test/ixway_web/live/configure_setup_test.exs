defmodule IxwayWeb.ConfigureSetupTest do
  @moduledoc """
  Settings › Setup (ADR-0248 decision 7): the readiness rows each viewer may
  see, the path to a first successful request, recent changes with Restore, and
  Load prices. Its rows' states are `Ixway.Setup.ReadinessTest`'s; this is
  what each role sees and may do with them.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Gateway.Key
  alias Ixway.Operator.{Operation, Setting, Settings, SettingsCache}
  alias Ixway.Repo

  describe "an owner" do
    setup %{conn: conn} do
      %{conn: log_in_user(conn, user_fixture(%{role: "owner"}))}
    end

    test "sees all nine rows, each with a state word, its docs and its place", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/configure/setup")

      for id <-
            ~w(providers client_keys pricing routing_profiles routing_policy mail labeling data sign_in) do
        assert has_element?(view, "#setup-row-#{id} .ix-setup-state"), id
        assert has_element?(view, "#setup-docs-#{id}[href^='/docs/']"), id
        assert has_element?(view, "#setup-where-#{id}[href^='/configure/']"), id
      end

      assert has_element?(view, "#setup-row-providers", "Not set")

      assert has_element?(
               view,
               "#setup-docs-pricing[href='/docs/pricing#refreshing-provider-pricing']"
             )

      assert has_element?(view, "#setup-where-sign_in[href='/configure/access?tab=security']")
      assert has_element?(view, "#setup-where-routing_profiles[href='/configure/routing']")
      assert has_element?(view, "#setup-row-labeling", "Optional")
      assert has_element?(view, "#setup-progress", "of 8")
      assert has_element?(view, "#setup > #setup-progress:first-child [role=meter]")
      refute has_element?(view, "#setup-guides")
    end

    test "the path starts at adding a provider", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/configure/setup")

      assert has_element?(view, "#setup-step-provider[data-state=next]", "Connect a provider")
      assert has_element?(view, "#setup-step-first_request[data-state=todo]")
      assert has_element?(view, "#setup-step-first_request a[href='/requests?mode=live']")
    end

    test "the optional Intelligence invitation follows a client request and can be deferred per owner",
         %{conn: conn} do
      put_backend()
      {:ok, before_request, _} = live(conn, "/configure/setup")
      refute has_element?(before_request, "#setup-intelligence-invitation")
      Ixway.EfficiencyFixtures.seed(requests: 1)

      {:ok, view, _} = live(conn, "/configure/setup")
      assert has_element?(view, "#setup-step-first_request[data-state=done]")

      assert has_element?(
               view,
               "#setup-intelligence-invitation a[href='/configure/intelligence']"
             )

      settings = Repo.all(from s in Setting, order_by: s.key)
      keys = Repo.all(from k in Key, order_by: k.id, select: {k.id, k.credential_version})
      view |> element("#setup-intelligence-later") |> render_click()
      assert Repo.all(from s in Setting, order_by: s.key) == settings
      assert Repo.all(from k in Key, order_by: k.id, select: {k.id, k.credential_version}) == keys
      assert has_element?(view, "#setup-row-labeling", "Optional")
      refute has_element?(view, "#setup-intelligence-invitation")
      {:ok, again, _} = live(conn, "/configure/setup")
      refute has_element?(again, "#setup-intelligence-invitation")
      assert has_element?(again, "#setup-where-labeling")
      other_conn = Phoenix.ConnTest.build_conn() |> log_in_user(user_fixture(%{role: "owner"}))
      {:ok, other, _} = live(other_conn, "/configure/setup")
      assert has_element?(other, "#setup-intelligence-invitation")
    end

    test "a row's place opens its area", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/configure/setup")

      view |> element("#setup-where-data") |> render_click()
      assert_patch(view, "/configure/data")
      assert has_element?(view, "#setting-gateway-raw_capture")
    end

    test "Load prices queues the pricing refresh operation", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/configure/setup")
      # Nothing to price yet, so nothing to load.
      refute has_element?(view, "#setup-load-prices")

      put_backend()
      {:ok, view, _html} = live(conn, "/configure/setup")
      view |> element("#setup-load-prices") |> render_click()

      assert [%Operation{status: "queued", params: %{"source" => "setup"}}] =
               Repo.all(from o in Operation, where: o.kind == "pricing_seed")

      assert has_element?(view, "#setup-load-prices[disabled]", "Loading prices…")
    end

    test "a recent change undoes through History's Restore", %{conn: conn} do
      put_setting("retention.raw_capture_days", 14)
      backdate("retention.raw_capture_days")
      put_setting("retention.raw_capture_days", 30)

      {:ok, view, _html} = live(conn, "/configure/setup")

      [newest, older] =
        Repo.all(
          from c in Ixway.Operator.SettingChange,
            where: c.setting_key == "retention.raw_capture_days",
            order_by: [desc: c.inserted_at, desc: c.id]
        )
        |> Enum.take(2)

      assert has_element?(view, "#setup-change-#{newest.id}", "14 days → 30 days")
      # Restore undoes a key's newest change only.
      assert has_element?(view, "#setup-restore-#{newest.id}")
      refute has_element?(view, "#setup-restore-#{older.id}")

      view |> element("#setup-restore-#{newest.id}") |> render_click()

      assert Settings.value!("retention.raw_capture_days") == 14
      assert render(view) =~ "restored. It is in effect now."
    end
  end

  describe "a finance account" do
    setup %{conn: conn} do
      %{conn: log_in_user(conn, user_fixture(%{role: "finance"}))}
    end

    test "sees Pricing alone, and Load prices says who may run it", %{conn: conn} do
      put_backend()
      {:ok, view, _html} = live(conn, "/configure/setup")

      assert has_element?(view, "#setup-row-pricing")

      for id <-
            ~w(providers client_keys routing_profiles routing_policy mail labeling data sign_in),
          do: refute(has_element?(view, "#setup-row-#{id}"), id)

      assert has_element?(view, "#setup-progress", "of 1")
      assert has_element?(view, "#setup-load-prices[disabled]")

      assert has_element?(
               view,
               "#setup-load-prices-blocked",
               "Loading prices needs an owner or operator"
             )
    end

    test "a forged Load prices is refused and queues nothing", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/configure/setup")

      render_click(view, "setup_load_prices", %{})

      assert Repo.aggregate(from(o in Operation, where: o.kind == "pricing_seed"), :count) == 0
    end

    test "a forged Restore of a setting outside Pricing changes nothing", %{conn: conn} do
      put_setting("retention.raw_capture_days", 14)
      backdate("retention.raw_capture_days")
      put_setting("retention.raw_capture_days", 30)

      change =
        Repo.one(
          from c in Ixway.Operator.SettingChange,
            where: c.setting_key == "retention.raw_capture_days",
            order_by: [desc: c.inserted_at, desc: c.id],
            limit: 1
        )

      {:ok, view, _html} = live(conn, "/configure/setup")

      # It is not listed for them, and a forged one is refused by the write.
      refute has_element?(view, "#setup-change-#{change.id}")

      render_click(view, "restore_setting", %{
        "key" => "retention.raw_capture_days",
        "change" => change.id,
        "revision" => Settings.revision("retention.raw_capture_days"),
        "to" => "before"
      })

      assert Settings.value!("retention.raw_capture_days") == 30
    end
  end

  describe "a security admin" do
    setup %{conn: conn} do
      %{conn: log_in_user(conn, user_fixture(%{role: "security_admin"}))}
    end

    test "sees Data & privacy, and none of the gateway rows", %{conn: conn} do
      put_backend()
      {:ok, view, _html} = live(conn, "/configure/setup")

      assert has_element?(view, "#setup-row-data")
      assert has_element?(view, "#setup-where-data[href='/configure/data']")

      for id <- ~w(providers client_keys pricing routing_profiles routing_policy mail labeling),
          do: refute(has_element?(view, "#setup-row-#{id}"), id)

      # The path shows, without the pricing count only Pricing's readers see.
      refute has_element?(view, "#setup-step-prices")
      refute has_element?(view, "#setup-step-prices .text-muted")
    end

    test "a forged Load prices is refused", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/configure/setup")
      render_click(view, "setup_load_prices", %{})
      assert Repo.aggregate(from(o in Operation, where: o.kind == "pricing_seed"), :count) == 0
    end
  end

  defp put_backend do
    snapshot = Ixway.Gateway.Registry.snapshot()
    on_exit(fn -> Ixway.Gateway.Registry.restore(snapshot) end)

    :ok =
      Ixway.Gateway.Registry.put_backend(%Ixway.Gateway.Backend{
        id: "setup-cloud",
        provider: :anthropic,
        dialect: :anthropic,
        models: ["setup-a"]
      })
  end

  # Changes are stamped to the second; the first of two moves a minute back so
  # newest-first reads them in the order they were made.
  defp backdate(key) do
    Repo.update_all(
      from(c in Ixway.Operator.SettingChange, where: c.setting_key == ^key),
      set: [inserted_at: DateTime.add(DateTime.utc_now(:second), -60)]
    )
  end

  # The settings cache is node-global and outlives the sandbox's rollback.
  defp put_setting(key, value) do
    table = SettingsCache.table()
    cached = :ets.lookup(table, key)

    on_exit(fn ->
      :ets.delete(table, key)
      Enum.each(cached, &:ets.insert(table, &1))
    end)

    {:ok, _} = Settings.put(key, value, nil, "setup-test")
  end
end
