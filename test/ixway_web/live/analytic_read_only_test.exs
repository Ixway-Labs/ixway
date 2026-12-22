defmodule IxwayWeb.AnalyticReadOnlyTest do
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias Ixway.Efficiency.Scan
  alias Ixway.Repo

  alias IxwayWeb.{
    AccessPolicy,
    BillingLive,
    HarnessLive,
    OverviewLive,
    ReconcileLive,
    SettingsLive
  }

  setup :register_and_log_in_owner

  setup do
    original = Application.fetch_env(:ixway, :demo_runtime)

    on_exit(fn ->
      case original do
        {:ok, runtime} -> Application.put_env(:ixway, :demo_runtime, runtime)
        :error -> Application.delete_env(:ixway, :demo_runtime)
      end
    end)

    :ok
  end

  test "read dispatch excludes side-effectful events even when previously called read events" do
    for event <-
          ~w(mint save_setting reset_setting start_codex_login cancel_codex_login clear_codex_login validate_codex codex_models_all dismiss_token) do
      refute AccessPolicy.read_interaction?(SettingsLive, event)
    end

    for event <- ~w(upload validate reconcile download) do
      refute AccessPolicy.read_interaction?(ReconcileLive, event)
    end

    refute AccessPolicy.read_interaction?(HarnessLive, "use_client_login")
    refute AccessPolicy.read_interaction?(BillingLive, "draft")
    refute AccessPolicy.read_interaction?(OverviewLive, "scan")
    refute AccessPolicy.read_interaction?(nil, "refresh")
    assert AccessPolicy.read_interaction?(OverviewLive, "share")
    assert AccessPolicy.read_interaction?(IxwayWeb.WorkforceLive, "paginate")
    assert AccessPolicy.read_interaction?(IxwayWeb.WorkforceLive, "page_size")
  end

  # Every event the session page handles only changes what it shows. One
  # missing here is refused as a command and asks an unassured reader to
  # sign in again (a Network row once did).
  test "every session page event is a read interaction" do
    events =
      [
        "lib/ixway_web/live/session_live/show.ex"
        | Path.wildcard("lib/ixway_web/live/session_live/show/**/*.ex")
      ]
      |> Enum.flat_map(fn file ->
        Regex.scan(~r/defp authorized_handle_event\("([a-z_]+)"/, File.read!(file),
          capture: :all_but_first
        )
      end)
      |> List.flatten()
      |> Enum.uniq()

    assert "select_network" in events

    for event <- events,
        do: assert(AccessPolicy.read_interaction?(IxwayWeb.SessionLive.Show, event), event)
  end

  test "frozen analytics retain scoped refresh and filter interactions", %{conn: conn} do
    Application.put_env(:ixway, :demo_runtime, %{read_only: true})
    {:ok, overview, _html} = live(conn, ~p"/organization")
    render_click(overview, "refresh", %{"section" => "units"})
    refute render_async(overview) =~ "Your current permissions cannot perform this action."
    render_click(overview, "share", %{"by" => "unit"})
    refute render_async(overview) =~ "Your current permissions cannot perform this action."

    for route <- [
          "/organization",
          "/spend",
          "/agents/composition",
          "/cache",
          "/waste",
          "/sessions",
          "/requests",
          "/outputs",
          "/routing",
          "/workforce",
          "/inference-debt?method=repeats"
        ] do
      {:ok, view, _html} = live(conn, route)
      render_async(view)
      render_click(view, "clear", %{})
      refute render_async(view) =~ "Your current permissions cannot perform this action."
    end
  end

  test "read-only findings filters work but scans remain commands", %{conn: conn} do
    Application.put_env(:ixway, :demo_runtime, %{read_only: true})
    {:ok, view, _html} = live(conn, ~p"/efficiency")
    render_async(view)
    render_click(view, "filter", %{"filter" => %{"status" => "open", "project_id" => ""}})
    assert_patch(view, "/efficiency?status=open")
    before = Repo.aggregate(Scan, :count)
    render_click(view, "scan", %{})
    assert Repo.aggregate(Scan, :count) == before
  end
end
