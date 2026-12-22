defmodule IxwayWeb.Plugs.AdminAuthThrottleTest do
  # Mutates the deployment admin token in application env.
  use IxwayWeb.ConnCase, async: false

  @admin_token "admin-auth-throttle-test-token-0123456789"

  setup %{conn: conn} do
    original = Application.fetch_env(:ixway, :admin_api_token)
    Application.put_env(:ixway, :admin_api_token, @admin_token)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:ixway, :admin_api_token, value)
        :error -> Application.delete_env(:ixway, :admin_api_token)
      end
    end)

    # Exhausted budgets are cached per node for the whole window, so each test
    # gets its own source and cannot refuse another test's requests.
    n = System.unique_integer([:positive])
    {:ok, conn: %{conn | remote_ip: {10, 77, div(n, 256) |> rem(256), rem(n, 256)}}}
  end

  defp keys(conn, authorization) do
    conn
    |> put_req_header("authorization", authorization)
    |> get(~p"/api/admin/keys")
  end

  test "the Bearer scheme is case-insensitive for the deployment token", %{conn: conn} do
    for scheme <- ["Bearer", "bearer", "BEARER"] do
      assert conn |> keys(scheme <> " " <> @admin_token) |> json_response(200)
    end
  end

  @tag :regression
  test "failed credentials from one source are refused with 429 before verification",
       %{conn: conn} do
    # The budget admits 30 failures; the failure beyond it exhausts the window.
    for _ <- 1..31 do
      assert conn |> keys("Bearer wrong-token") |> json_response(401)
    end

    refused = keys(conn, "Bearer wrong-token")
    assert json_response(refused, 429)["error"]["type"] == "rate_limit_error"
    assert get_resp_header(refused, "retry-after") == ["300"]

    # The valid token waits too: the refusal precedes every comparison.
    assert conn |> keys("Bearer " <> @admin_token) |> json_response(429)

    # Another source keeps working.
    other = %{conn | remote_ip: {10, 78, 0, 1}}
    assert other |> keys("Bearer " <> @admin_token) |> json_response(200)
  end

  test "valid credentials and absent credentials spend nothing", %{conn: conn} do
    for _ <- 1..40 do
      assert conn |> keys("Bearer " <> @admin_token) |> json_response(200)
      assert conn |> get(~p"/api/admin/keys") |> json_response(401)
    end

    assert conn |> keys("Bearer wrong-token") |> json_response(401)
  end
end
