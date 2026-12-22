defmodule IxwayWeb.DashboardsRenderTest do
  @moduledoc """
  What a dashboard's widgets draw, from the committed query corpus: the chart
  `Ixway.Query.choose_viz/2` picks, the result in the table slot, and the
  disclosure line with its unpriced count.
  """

  use Ixway.QueryCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures, only: [authenticated_fixture: 1]
  import IxwayWeb.ConnCase, only: [log_in_user: 2]
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Accounts.User
  alias Ixway.Dashboards
  alias Ixway.Dashboards.Dashboard
  alias Ixway.Repo

  @endpoint IxwayWeb.Endpoint

  @base %{"from" => "requests", "time_range" => %{"last" => "7d"}}

  setup do
    seed_corpus()

    owner =
      Repo.insert!(%User{
        email: "dash-render-#{Ecto.UUID.generate()}@example.com",
        role: "owner",
        status: "active",
        people_read: true,
        content_read: true,
        confirmed_at: DateTime.utc_now(:second)
      })
      |> authenticated_fixture()

    on_exit(fn ->
      :ok = Sandbox.checkout(Repo, sandbox: false)

      try do
        Repo.delete_all(from d in Dashboard, where: d.owner_id == ^owner.id)
        Ixway.QueryCase.purge()
        Repo.delete_all(from u in User, where: u.id == ^owner.id)
      after
        Sandbox.checkin(Repo)
      end
    end)

    %{owner: owner}
  end

  defp widget(title, spec, viz),
    do: %{"title" => title, "spec" => Map.merge(@base, spec), "viz" => viz}

  defp open(owner, widgets) do
    {:ok, dash} = Dashboards.create(owner, %{"name" => "Render", "widgets" => widgets})
    {:ok, view, _html} = live(log_in_user(build_conn(), owner), "/dashboards/#{dash.id}")
    settle(view)
    {view, Enum.map(dash.widgets, & &1["id"])}
  end

  # Widgets run one after another, so each render_async waits for one.
  defp settle(view, left \\ 20) do
    render_async(view)
    if left > 0 and has_element?(view, "[id$=-loading]"), do: settle(view, left - 1)
  end

  test "each viz type draws from its result and carries the table beside it", %{owner: owner} do
    over_time = %{"group_by" => [%{"time" => "day"}, "model"], "shape" => "timeseries"}

    {view, [spend, tokens, latency, models, share, total]} =
      open(owner, [
        widget("Spend", Map.put(over_time, "aggregate", [%{"sum" => "cost_usd"}]), "auto"),
        widget("Count", Map.merge(over_time, %{"aggregate" => [%{"count" => true}]}), "line"),
        widget("Latency", Map.put(over_time, "aggregate", [%{"p95" => "ttft_ms"}]), "auto"),
        widget(
          "By model",
          %{"group_by" => ["model"], "aggregate" => [%{"count" => true}], "shape" => "bar"},
          "auto"
        ),
        widget(
          "Share",
          %{"group_by" => ["model"], "aggregate" => [%{"count" => true}], "shape" => "pie"},
          "auto"
        ),
        widget("Total", %{"aggregate" => [%{"count" => true}], "shape" => "stat"}, "auto")
      ])

    # Additive measure over time and one key: stacked. A line when asked, and
    # for a percentile, which is never stacked.
    assert has_element?(view, "#widget-#{spend}-kind[data-kind=stacked] #widget-#{spend}-chart")
    assert has_element?(view, "#widget-#{spend}-viz-table [role=grid]")
    assert has_element?(view, "#widget-#{tokens}-kind[data-kind=line] #widget-#{tokens}-chart")
    assert has_element?(view, "#widget-#{latency}-kind[data-kind=line] #widget-#{latency}-chart")

    assert has_element?(view, "#widget-#{models}-kind[data-kind=bar] #widget-#{models}-chart")
    assert has_element?(view, "#widget-#{models}-viz-table", "opus")
    assert has_element?(view, "#widget-#{share}-kind[data-kind=donut] #widget-#{share}-chart")

    assert has_element?(view, "#widget-#{total}-kind[data-kind=table] #widget-#{total}-stat")
    assert has_element?(view, "#widget-#{total}-stat", "5")
  end

  test "the disclosure line prints population, window, freshness and the unpriced count",
       %{owner: owner} do
    {view, [spend, models]} =
      open(owner, [
        widget(
          "Spend by model",
          %{"group_by" => ["model"], "aggregate" => [%{"sum" => "cost_usd"}], "shape" => "bar"},
          "auto"
        ),
        widget(
          "Requests by model",
          %{"group_by" => ["model"], "aggregate" => [%{"count" => true}], "shape" => "bar"},
          "auto"
        )
      ])

    assert has_element?(view, "#widget-#{spend}-disclosure", "requests · 2 rows")
    assert has_element?(view, "#widget-#{spend}-disclosure", " · read ")
    refute has_element?(view, "#widget-#{spend}-disclosure", "as of ")

    assert has_element?(
             view,
             "#widget-#{spend}-disclosure",
             "1 unpriced request is not in this amount"
           )

    # No money, no unpriced claim.
    refute has_element?(view, "#widget-#{models}-disclosure", "unpriced")
  end

  test "a stacked chart of a ratio cannot be stored, so none is drawn", %{owner: owner} do
    spec = %{"group_by" => [%{"time" => "day"}, "model"], "aggregate" => [%{"p95" => "ttft_ms"}]}

    assert {:error, {:invalid, [%{path: path}]}} =
             Dashboards.create(owner, %{
               "name" => "Bad",
               "widgets" => [widget("Latency", Map.put(spec, "shape", "timeseries"), "stacked")]
             })

    assert path =~ "viz"
  end
end
