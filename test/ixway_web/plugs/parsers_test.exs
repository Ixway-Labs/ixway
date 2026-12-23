defmodule IxwayWeb.Plugs.ParsersTest do
  use IxwayWeb.ConnCase, async: true

  alias Ixway.Execution
  alias Ixway.Execution.Project
  alias Ixway.Repo

  @machine_paths ["/api/telemetry/outcomes", "/api/admin/keys", "/v1/ixway/quotes"]

  defp json_conn(conn, path, body) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post(path, body)
  end

  test "an anonymous body on an authenticated machine path is refused without being decoded" do
    big = ~s({"x":") <> String.duplicate("a", 9 * 1024 * 1024) <> ~s("})

    for path <- @machine_paths do
      # Invalid JSON would be a 400 if the endpoint parsed before authentication.
      conn = json_conn(build_conn(), path, ~s({"broken":))
      assert conn.status == 401, "#{path} answered #{conn.status}"
      assert conn.body_params == %Plug.Conn.Unfetched{aspect: :body_params}

      # An oversized anonymous body is refused the same way, never decoded.
      conn = json_conn(build_conn(), path, big)
      assert conn.status == 401, "#{path} answered #{conn.status}"
    end
  end

  test "path spellings the router normalizes to a machine path are deferred too" do
    variants = [
      "/api//admin/keys",
      "/api/%61dmin/keys",
      "/api/telemetry//outcomes",
      "/api/%74elemetry/outcomes",
      "/v1//ixway/quotes",
      "/v1/%69xway/quotes"
    ]

    for path <- variants do
      conn = json_conn(build_conn(), path, ~s({"broken":))
      refute conn.status == 400, "#{path} was parsed before authentication"
      assert conn.body_params == %Plug.Conn.Unfetched{aspect: :body_params}, path
    end
  end

  test "an authenticated caller is still parsed, with the same errors for malformed JSON" do
    default = Repo.get!(Project, Project.default_id())

    {:ok, _credential, token} =
      Execution.create_credential(default.id, %{
        name: "parse-#{System.unique_integer([:positive])}"
      })

    assert_error_sent 400, fn ->
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> json_conn("/api/telemetry/outcomes", ~s({"trace_id":))
    end

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> json_conn("/api/telemetry/outcomes", ~s({"trace_id":"4bf92f3577b34da6a3ce929d0e0e4736"}))

    # Parsed (the params reached the controller), then refused on its own validation.
    assert conn.status in [400, 422]
    assert conn.body_params["trace_id"] == "4bf92f3577b34da6a3ce929d0e0e4736"
  end

  test "an authenticated JSON body is read up to 8 MB and refused past it" do
    default = Repo.get!(Project, Project.default_id())

    {:ok, _credential, token} =
      Execution.create_credential(default.id, %{
        name: "parse-#{System.unique_integer([:positive])}"
      })

    send_body = fn size ->
      # `{"x":""}` is 8 bytes.
      body = ~s({"x":") <> String.duplicate("a", size - 8) <> ~s("})

      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> json_conn("/api/telemetry/outcomes", body)
    end

    conn = send_body.(8_000_000)
    assert conn.status in [400, 422]
    assert byte_size(conn.body_params["x"]) == 7_999_992

    assert_error_sent 413, fn -> send_body.(8_000_001) end
  end
end
