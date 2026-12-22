defmodule IxwayWeb.QueryControllerTest do
  @moduledoc """
  The two calls Ask is built against: `GET /api/admin/query/describe` and
  `POST /api/admin/query`, over the admin bearer, with every outcome the
  controller maps to a status.
  """

  use IxwayWeb.ConnCase, async: false

  alias Ixway.Operator.Settings

  @admin_token "query-api-test-token"

  setup %{conn: conn} do
    original = Application.get_env(:ixway, :admin_api_token)
    Application.put_env(:ixway, :admin_api_token, @admin_token)
    on_exit(fn -> Application.put_env(:ixway, :admin_api_token, original) end)

    {:ok, conn: put_req_header(conn, "authorization", "Bearer " <> @admin_token)}
  end

  test "describe publishes the model with resolved options and the limits", %{conn: conn} do
    assert %{"data" => data} = conn |> get(~p"/api/admin/query/describe") |> json_response(200)

    assert Enum.map(data["entities"], & &1["name"]) ==
             ~w(requests sessions spend turns keys projects agents tool_calls attributions
                work_products outputs principals org_units runs spans outcomes artifacts feedback prices)

    requests = Enum.find(data["entities"], &(&1["name"] == "requests"))
    assert requests["requires_time_range"]
    assert requests["time_field"] == "requested_at"

    status = Enum.find(requests["dimensions"], &(&1["name"] == "status"))
    assert status["options"] == ~w(ok upstream_error gateway_error client_cancelled)
    assert status["operators"] == ~w(eq neq in nin exists)

    cost = Enum.find(requests["measures"], &(&1["name"] == "cost_usd"))
    assert cost["aggregations"] == ~w(sum avg p50 p95 max)

    assert data["limits"]["row_cap"] == 10_000
    assert data["limits"]["max_window_days"] == 90
    assert "7d" in data["limits"]["last_presets"]
    assert "timeseries" in data["shapes"]
  end

  test "a spec runs under the universal scope and answers with the result's wire form", %{
    conn: conn
  } do
    body = %{"from" => "projects", "aggregate" => [%{"count" => true}], "shape" => "stat"}
    assert %{"data" => data} = conn |> post(~p"/api/admin/query", body) |> json_response(200)

    assert data["entity"] == "projects"
    assert data["shape"] == "stat"
    assert [%{"count" => count}] = data["rows"]
    assert is_integer(count)
    assert [%{"name" => "count", "kind" => "measure", "unit" => "count"}] = data["columns"]
    assert is_binary(data["result_id"])
    assert data["spec"]["from"] == "projects"
    refute data["truncated"]
  end

  test "an invalid spec is 422 with a problem per path", %{conn: conn} do
    body = %{"from" => "requests", "group_by" => ["nope"], "aggregate" => [%{"sum" => "nope"}]}

    assert %{"error" => %{"type" => "invalid_spec", "details" => %{"problems" => problems}}} =
             error = conn |> post(~p"/api/admin/query", body) |> json_response(422)

    assert Enum.map(problems, & &1["path"]) == ["group_by[0]", "aggregate[0]"]
    assert Enum.all?(problems, &is_binary(&1["message"]))
    # The sentence repeats each problem, so a person can fix the spec from it.
    assert error["error"]["message"] =~ "group_by[0]"
  end

  test "a disabled surface is 503", %{conn: conn} do
    {:ok, _} = Settings.put("query.enabled", false, nil, "test")
    on_exit(fn -> Settings.reset("query.enabled", nil, "test") end)

    assert %{"error" => %{"type" => "disabled", "message" => "The query surface" <> _}} =
             conn |> post(~p"/api/admin/query", %{"from" => "projects"}) |> json_response(503)
  end

  test "both calls need the bearer" do
    conn = build_conn()
    assert conn |> get(~p"/api/admin/query/describe") |> response(401)
    assert conn |> post(~p"/api/admin/query", %{"from" => "projects"}) |> response(401)
  end

  @tag :regression
  test "a database failure names only its SQLSTATE condition, never the message or detail" do
    error = %Postgrex.Error{
      postgres: %{
        code: :unique_violation,
        message: "duplicate key value violates unique constraint",
        detail: "Key (email)=(someone@example.test) already exists."
      }
    }

    assert IxwayWeb.QueryController.failure_details(error) == %{"reason" => "unique_violation"}
    assert IxwayWeb.QueryController.failure_details({:shutdown, "pool detail"}) == nil
  end
end
