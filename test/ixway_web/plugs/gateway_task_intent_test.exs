defmodule IxwayWeb.Plugs.GatewayTaskIntentTest do
  @moduledoc """
  The `x-ixway-task` header and the agent signal on the real request path:
  advisory (never a 4xx), never forwarded upstream, and never persisted when
  it names no task the profile defines.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{IntentSessions, Keys, Registry}
  alias Ixway.Gateway.Routing.TaskIntent
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  @a %{backend: "lane-a", model: "model-a"}
  @b %{backend: "lane-b", model: "model-b"}

  setup do
    stub = StubProvider.start(notify: self(), always: "happy-json")
    original = Application.get_env(:ixway, Ixway.Gateway)

    backend = fn id, model ->
      %{
        id: id,
        dialect: :anthropic,
        engine: :cloud,
        base_url: stub,
        auth: :none,
        models: [model],
        priority: 10
      }
    end

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [backend.("lane-a", "model-a"), backend.("lane-b", "model-b")],
      aliases: [],
      intents: [
        %{
          name: "ixway/tasks",
          capability: :standard,
          mode: :enforce,
          targets: [@a, @b],
          strategy:
            {TaskIntent,
             [
               tasks: [
                 %{name: "ui", definition: "Front-end work.", targets: [@b]},
                 %{name: "subagent", targets: [@b]}
               ]
             ]}
        }
      ],
      declared_capabilities: [
        %{backend: "lane-a", model: "model-a", class: :standard, capabilities: [:completion]},
        %{backend: "lane-b", model: "model-b", class: :standard, capabilities: [:completion]}
      ],
      baseline: nil,
      raw_capture: true
    )

    Registry.reload()
    IntentSessions.reset()

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      IntentSessions.reset()
    end)

    {:ok, _key, token} =
      Keys.create_key(%{name: "task-key-#{System.unique_integer([:positive])}"})

    %{token: token}
  end

  test "a stated task routes to its lane and is recorded", %{token: token} do
    session = "task-#{System.unique_integer([:positive])}"
    conn = request(token, [{"x-ixway-session-id", session}, {"x-ixway-task", "ui"}])

    assert conn.status == 200
    assert get_resp_header(conn, "x-ixway-resolved-model") == ["model-b"]
    assert_receive {:stub_hit, _, %{headers: headers}}
    refute List.keymember?(headers, "x-ixway-task", 0)

    row = record(session)
    replay = row.routing_decision["strategy"]["replay"]
    assert replay["feature_values"]["label"] == "ui"
    assert replay["feature_values"]["source"] == "header"
    assert replay["pin_scope"] == "ui"
    assert row.routing_decision["feature_values"]["intent_pin"]["scope"] == "ui"
  end

  test "an unknown or malformed task is not refused, not forwarded and not stored", %{
    token: token
  } do
    for value <- ["billing_secret_lane", "Robert'); DROP TABLE"] do
      session = "task-#{System.unique_integer([:positive])}"
      conn = request(token, [{"x-ixway-session-id", session}, {"x-ixway-task", value}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["model-a"]
      assert_receive {:stub_hit, _, %{headers: headers}}
      refute List.keymember?(headers, "x-ixway-task", 0)

      row = record(session)
      assert row.routing_decision["strategy"]["replay"]["fallback"] == "unknown_explicit_task"
      refute Jason.encode!(row.routing_decision) =~ "billing_secret"
      refute Jason.encode!(row.routing_decision) =~ "DROP TABLE"
    end
  end

  test "a sub-agent request takes the subagent lane; the header still wins", %{token: token} do
    session = "task-#{System.unique_integer([:positive])}"

    conn =
      request(token, [{"x-ixway-session-id", session}, {"x-claude-code-agent-id", "agent-7"}])

    assert get_resp_header(conn, "x-ixway-resolved-model") == ["model-b"]

    row = record(session)
    assert row.routing_decision["strategy"]["replay"]["feature_values"]["source"] == "agent"

    session = "task-#{System.unique_integer([:positive])}"

    conn =
      request(token, [
        {"x-ixway-session-id", session},
        {"x-claude-code-agent-id", "agent-7"},
        {"x-ixway-task", "ui"}
      ])

    assert get_resp_header(conn, "x-ixway-resolved-model") == ["model-b"]

    assert record(session).routing_decision["strategy"]["replay"]["feature_values"]["source"] ==
             "header"
  end

  test "a root that names itself with x-ixway-agent-id is not a sub-agent", %{token: token} do
    session = "task-#{System.unique_integer([:positive])}"
    conn = request(token, [{"x-ixway-session-id", session}, {"x-ixway-agent-id", "root-1"}])

    assert get_resp_header(conn, "x-ixway-resolved-model") == ["model-a"]
    assert record(session).routing_decision["strategy"]["replay"]["fallback"] == "no_label"

    session = "task-#{System.unique_integer([:positive])}"

    conn =
      request(token, [
        {"x-ixway-session-id", session},
        {"x-ixway-agent-id", "child-1"},
        {"x-ixway-parent-agent-id", "root-1"}
      ])

    assert get_resp_header(conn, "x-ixway-resolved-model") == ["model-b"]

    assert record(session).routing_decision["strategy"]["replay"]["feature_values"]["source"] ==
             "agent"
  end

  test "a request stating nothing keeps declared order", %{token: token} do
    session = "task-#{System.unique_integer([:positive])}"
    conn = request(token, [{"x-ixway-session-id", session}])

    assert conn.status == 200
    assert get_resp_header(conn, "x-ixway-resolved-model") == ["model-a"]
    assert record(session).routing_decision["strategy"]["replay"]["fallback"] == "no_label"
  end

  defp record(session) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
  end

  defp request(token, headers) do
    body =
      Jason.encode!(%{
        "model" => "ixway/tasks",
        "max_tokens" => 32,
        "stream" => false,
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    conn =
      conn(:post, "/v1/messages", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)

    headers
    |> Enum.reduce(conn, fn {name, value}, acc -> put_req_header(acc, name, value) end)
    |> Gateway.call([])
  end
end
