defmodule IxwayWeb.ExploreExportControllerTest do
  @moduledoc """
  `GET /explore/export.csv`: the spec is re-run under the viewer's scope,
  the rows come back as CSV with prose left out unless asked for, a cell
  that needs quoting is quoted, and every failure the query surface can
  answer maps to a status.
  """

  use IxwayWeb.ConnCase, async: true, group: :query_readers

  alias IxwayWeb.ExploreExportController

  setup :register_and_log_in_user

  defp encode(spec), do: spec |> Jason.encode!() |> Base.url_encode64(padding: false)

  test "exports the rows as CSV with the columns as the header", %{conn: conn} do
    spec = %{"from" => "projects", "group_by" => ["status"], "aggregate" => [%{"count" => true}]}
    conn = get(conn, ~p"/explore/export.csv?spec=#{encode(spec)}")

    assert response_content_type(conn, :csv)
    assert get_resp_header(conn, "content-disposition") |> hd() =~ ~r/ixway-projects-.*\.csv/
    assert get_resp_header(conn, "x-ixway-truncated") == ["false"]
    assert [header | rows] = conn.resp_body |> String.trim() |> String.split("\n")
    assert header == "status,count"
    assert Enum.any?(rows, &(&1 =~ ~r/^active,\d+$/))
  end

  test "the file names its period and carries its filter", %{conn: conn} do
    spec = %{
      "from" => "requests",
      "time_range" => %{"window" => "last_month"},
      "where" => %{"model" => %{"eq" => "claude-x"}},
      "group_by" => ["model"],
      "aggregate" => [%{"sum" => "cost_usd"}]
    }

    conn = get(conn, ~p"/explore/export.csv?spec=#{encode(spec)}")

    today = Date.utc_today()
    last = today |> Date.beginning_of_month() |> Date.add(-1) |> Date.beginning_of_month()
    this = Date.beginning_of_month(today)

    [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ ~s(filename="ixway-requests-#{last}-to-#{this}.csv")
    assert get_resp_header(conn, "x-ixway-period-from") == ["#{last}T00:00:00Z"]
    assert get_resp_header(conn, "x-ixway-period-to") == ["#{this}T00:00:00Z"]
    assert [filter] = get_resp_header(conn, "x-ixway-filter")
    assert Jason.decode!(filter) == %{"model" => %{"eq" => "claude-x"}}

    # The planner's unpriced count leaves with the summed cost.
    [header | _] = String.split(conn.resp_body, "\n")
    assert header == "model,sum_cost_usd,unpriced_cost_usd"
  end

  test "prose columns are left out unless prose=true", %{conn: conn} do
    spec = %{"from" => "sessions", "time_range" => %{"last" => "7d"}}
    conn = get(conn, ~p"/explore/export.csv?spec=#{encode(spec)}")
    [header | _] = String.split(conn.resp_body, "\n")
    refute header =~ "purpose"

    conn = get(conn, ~p"/explore/export.csv?spec=#{encode(spec)}&prose=true")
    [header | _] = String.split(conn.resp_body, "\n")
    assert header =~ "purpose"
  end

  test "a cell with a comma, a quote or a newline is quoted" do
    assert ExploreExportController.line(["a", nil, 1, true, "x,y", ~s(say "hi"), "two\nlines"]) ==
             ~s(a,,1,true,"x,y","say ""hi""","two\nlines"\n)
  end

  test "an invalid spec, a bad encoding and a missing spec answer 422 with the reason", %{
    conn: conn
  } do
    conn = get(conn, ~p"/explore/export.csv?spec=#{encode(%{"from" => "nope"})}")
    assert conn.status == 422
    assert conn.resp_body =~ "from: unknown entity"

    conn = get(conn, ~p"/explore/export.csv?spec=%%%")
    assert conn.status == 422

    conn = get(conn, ~p"/explore/export.csv")
    assert conn.status == 422
  end

  test "needs a login" do
    conn = build_conn() |> get(~p"/explore/export.csv?spec=e30")
    assert redirected_to(conn) == ~p"/users/log-in"
  end
end
