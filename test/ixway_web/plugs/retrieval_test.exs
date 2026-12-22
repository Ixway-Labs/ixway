defmodule IxwayWeb.Plugs.RetrievalTest do
  @moduledoc """
  The retrieval channel on the wire: `POST /mcp` answers the MCP subset a
  client needs to find and call `ixway_retrieve`, a marker redeems to the
  exact original for the key that shaped it and to nobody else, the switch
  turns the endpoint off, and nothing here ever touches Postgres.
  """

  # The key ETS tables, the originals store and the environment.
  use Ixway.DataCase, async: false

  import Plug.Test
  import Plug.Conn

  alias Ixway.Gateway.Keys
  alias Ixway.Shape.{Marker, Originals}
  alias IxwayWeb.Plugs.Retrieval

  setup do
    System.put_env("IXWAY_SHAPING_RETRIEVAL", "true")
    Originals.reset()

    on_exit(fn ->
      System.delete_env("IXWAY_SHAPING_RETRIEVAL")
      Originals.reset()
    end)

    {:ok, key, token} = Keys.create_key(%{name: "retrieve-#{System.unique_integer([:positive])}"})

    {:ok, _other, other_token} =
      Keys.create_key(%{name: "other-#{System.unique_integer([:positive])}"})

    %{key: key, token: token, other_token: other_token}
  end

  defp rpc(token, method, params \\ %{}, id \\ 1) do
    body =
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params})

    conn(:post, "/mcp", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
    |> put_req_header("x-api-key", token)
    |> Retrieval.call([])
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)

  test "initialize and tools/list advertise exactly one tool, ixway_retrieve", %{token: token} do
    conn = rpc(token, "initialize", %{"protocolVersion" => "2025-06-18"})
    assert conn.status == 200
    assert conn.halted

    assert %{"result" => %{"protocolVersion" => _, "serverInfo" => %{"name" => "ixway"}}} =
             json(conn)

    conn = rpc(token, "tools/list")
    assert %{"result" => %{"tools" => [tool]}} = json(conn)
    assert tool["name"] == "ixway_retrieve"
    assert tool["inputSchema"]["required"] == ["marker"]
  end

  test "a marker redeems to the exact original for the key that shaped it", %{
    key: key,
    token: token
  } do
    original = "line one\nline two\n\ttabbed \"quoted\" ünïcödé"
    marker = Marker.id(original)
    :ok = Originals.put(marker, original, key.id)

    conn =
      rpc(token, "tools/call", %{"name" => "ixway_retrieve", "arguments" => %{"marker" => marker}})

    assert conn.status == 200

    assert %{
             "id" => 1,
             "result" => %{
               "isError" => false,
               "content" => [%{"type" => "text", "text" => ^original}]
             }
           } =
             json(conn)
  end

  test "the marker is scanned out of whatever the model passes — bracketed, quoted, or the whole notice",
       %{key: key, token: token} do
    original = "kept\nlines"
    marker = Marker.id(original)
    :ok = Originals.put(marker, original, key.id)

    for arg <- [
          marker <> "]",
          " #{marker} ",
          "marker #{marker}",
          Marker.notice(3, 9, "lines", marker)
        ] do
      conn =
        rpc(token, "tools/call", %{"name" => "ixway_retrieve", "arguments" => %{"marker" => arg}})

      assert %{"result" => %{"isError" => false, "content" => [%{"text" => ^original}]}} =
               json(conn),
             "#{inspect(arg)} did not redeem"
    end
  end

  test "another key's marker, an unknown marker, and a malformed one all read as unknown", %{
    key: key,
    token: token,
    other_token: other_token
  } do
    original = "private"
    marker = Marker.id(original)
    :ok = Originals.put(marker, original, key.id)

    for {tok, m} <- [
          {other_token, marker},
          {token, Marker.id("never stored")},
          {token, "ixr-nope"}
        ] do
      conn =
        rpc(tok, "tools/call", %{"name" => "ixway_retrieve", "arguments" => %{"marker" => m}})

      assert conn.status == 200
      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} = json(conn)
      assert text =~ "unknown or expired"
    end
  end

  test "a malformed marker is never looked up or quoted back at length", %{token: token} do
    conn =
      rpc(token, "tools/call", %{
        "name" => "ixway_retrieve",
        "arguments" => %{"marker" => String.duplicate("x", 60_000)}
      })

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} = json(conn)
    assert text =~ "unknown or expired marker nil"
    assert byte_size(text) < 300
  end

  test "the notification is accepted empty, ping answers, and an unknown method is -32_601", %{
    token: token
  } do
    # A notification carries no id — that is what makes it one.
    conn =
      conn(:post, "/mcp", ~s({"jsonrpc":"2.0","method":"notifications/initialized"}))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)
      |> Retrieval.call([])

    assert conn.status == 202

    conn = rpc(token, "ping")
    assert %{"result" => %{}} = json(conn)

    conn = rpc(token, "resources/list")
    assert %{"error" => %{"code" => -32_601}} = json(conn)

    conn = rpc(token, "tools/call", %{"name" => "other_tool", "arguments" => %{}})
    assert %{"error" => %{"code" => -32_602}} = json(conn)
  end

  test "no credential is 401, a non-POST is 405, and a body that is not JSON-RPC is -32_600" do
    conn = conn(:post, "/mcp", ~s({"jsonrpc":"2.0","id":1,"method":"ping"})) |> Retrieval.call([])
    assert conn.status == 401
    assert conn.halted
  end

  test "GET is 405 and a JSON array body is refused", %{token: token} do
    conn = conn(:get, "/mcp") |> put_req_header("x-api-key", token) |> Retrieval.call([])
    assert conn.status == 405

    conn =
      conn(:post, "/mcp", "[]")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)
      |> Retrieval.call([])

    assert conn.status == 200
    assert %{"error" => %{"code" => -32_600}} = json(conn)
  end

  test "with the channel off the endpoint is not served", %{token: token} do
    System.put_env("IXWAY_SHAPING_RETRIEVAL", "false")
    conn = rpc(token, "ping")
    assert conn.status == 404
    assert conn.halted
    # ixway's own envelope (ADR-0136), not a borrowed provider shape.
    assert %{"error" => %{"type" => "not_found", "message" => "Retrieval is turned off" <> _}} =
             json(conn)

    refute Map.has_key?(json(conn), "type")
  end

  test "a path that is not /mcp passes through untouched" do
    conn = conn(:get, "/settings") |> Retrieval.call([])
    refute conn.halted
  end

  test "retrieval never queries Postgres", %{key: key, token: token} do
    original = "iron rule"
    :ok = Originals.put(Marker.id(original), original, key.id)
    parent = self()
    ref = make_ref()

    :telemetry.attach(
      ref,
      [:ixway, :repo, :query],
      fn _event, _measure, meta, _ -> send(parent, {:query, meta.source}) end,
      nil
    )

    rpc(token, "tools/call", %{
      "name" => "ixway_retrieve",
      "arguments" => %{"marker" => Marker.id(original)}
    })

    :telemetry.detach(ref)
    refute_receive {:query, _source}
  end
end
