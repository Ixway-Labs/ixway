defmodule IxwayWeb.DemoControllerTest do
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  alias Ixway.Demo.{IllustrativeSpend, Replay, Safety}
  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo

  setup do
    Ixway.DemoRuntime.setup()
    :ok
  end

  test "finance sees illustrative stored-usage coverage without content", %{conn: conn} do
    {context, replay} = prepare_demo()

    user =
      Ixway.AccountsFixtures.user_fixture(%{
        role: "finance",
        content_read: false,
        people_read: false
      })

    freeze_demo(context)
    assert Ixway.Access.read_population(Ixway.Access.scope(user)) == :org
    rows = Repo.all(from r in RequestRecord, where: r.id in ^replay.request_ids)
    report = IllustrativeSpend.compute(rows)
    assert report.covered_requests > 0
    body = conn |> log_in_user(user) |> get("/demo") |> html_response(200)
    assert body =~ "demo-finance-report"
    assert body =~ "UNPRICED"
    assert body =~ context.dataset_id
    assert body =~ "zero provider calls"
    assert body =~ IxwayWeb.DemoHTML.amount(report.illustrative_usd)
    assert body =~ "#{report.covered_requests} / #{report.requests} requests"
    refute body =~ "tool_use_id"
    refute body =~ "passwords"
  end

  test "individual sees provenance but no organization finance report", %{conn: conn} do
    {context, _replay} = prepare_demo()

    user =
      Ixway.AccountsFixtures.user_fixture(%{
        role: "member",
        content_read: false,
        people_read: false
      })

    freeze_demo(context)
    assert Ixway.Access.read_population(Ixway.Access.scope(user)) == :self
    body = conn |> log_in_user(user) |> get("/demo") |> html_response(200)
    assert body =~ "Demo provenance"
    assert body =~ "demo-finance-restricted"
    refute body =~ "demo-finance-report"
    refute body =~ "larkspur-fictional-usd-v2"
    refute body =~ "Rate-card coverage"
  end

  test "non-demo runtime is not exposed", %{conn: conn} do
    user = Ixway.AccountsFixtures.user_fixture()
    conn = log_in_user(conn, user)
    assert conn |> get("/demo") |> response(404) == "Not found"
  end

  test "unauthenticated requests use normal sign-in redirect", %{conn: conn} do
    {context, _replay} = prepare_demo()
    freeze_demo(context)
    assert conn |> get("/demo") |> redirected_to() == "/users/log-in"
  end

  defp prepare_demo do
    {:ok, context} =
      Safety.authorize_seed(
        dataset_id: "ixway-demo-v2-browser-test",
        anchored_at: DateTime.utc_now() |> DateTime.truncate(:second),
        specification: %{"days" => 14, "cycles" => 1}
      )

    {:ok, replay} = Replay.run(context, session_limit: 1)
    {context, replay}
  end

  defp freeze_demo(context) do
    Application.put_env(:ixway, :demo_runtime, %{read_only: true, context: context})
  end
end
