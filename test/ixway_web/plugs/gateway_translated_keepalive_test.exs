defmodule IxwayWeb.Plugs.GatewayTranslatedKeepaliveTest do
  @moduledoc """
  The translated path keeps a silent stream alive too (ADR-0175).

  This is where a proxy-timeout `524` comes from: an Anthropic client on a
  reasoning model behind an OpenAI-shaped upstream. Reasoning deltas are
  dropped in translation, so the response stayed pending — no status line,
  no byte — until the first visible text, and a proxy can close it at 125 s.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Egress.Keepalive
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.OpenAIStubProvider
  alias IxwayWeb.Plugs.Gateway

  @model "llama-keepalive"
  @keepalive_ms 40

  setup do
    on_exit(fn -> Observe.sync() end)

    reasoning = OpenAIStubProvider.start(always: "stream-reasoning")
    queued = OpenAIStubProvider.start(always: "happy-stream", delay_ms: 250)
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        backend("reasoning", reasoning, ["llama-keepalive"]),
        backend("queued", queued, ["llama-queued"])
      ],
      aliases: [],
      baseline: nil,
      raw_capture: true,
      stream_keepalive_ms: @keepalive_ms
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} =
      Keys.create_key(%{name: "translated-keepalive-#{System.unique_integer([:positive])}"})

    Keys.warm_cache()
    %{token: token}
  end

  defp backend(id, url, models) do
    %{id: id, dialect: :openai_chat, engine: :vllm, base_url: url, auth: :none, models: models}
  end

  defp messages(token, model) do
    session = "translated-keepalive-#{System.unique_integer([:positive])}"

    body =
      Jason.encode!(%{
        "model" => model,
        "max_tokens" => 64,
        "stream" => true,
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    conn =
      conn(:post, "/v1/messages", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)
      |> put_req_header("x-ixway-session-id", session)
      |> Gateway.call([])

    {conn, session}
  end

  defp settled(session) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
  end

  defp counter(name, labels) do
    labels = Enum.sort(labels)

    case Enum.find(Ixway.Metrics.snapshot(), &(&1.name == name and &1.labels == labels)) do
      nil -> 0
      series -> series.value
    end
  end

  # Comments before the first real event, which must be `message_start`.
  defp opening(body) do
    [head | _] = String.split(body, "event: message_start", parts: 2)
    {length(String.split(head, Keepalive.comment())) - 1, String.trim(head, Keepalive.comment())}
  end

  test "a model that only reasons for a while still sends bytes", %{token: token} do
    labels = [ingress_dialect: :anthropic, egress_path: :req_llm, phase: :commit]
    commits = counter("ixway_gateway_stream_keepalives_total", labels)

    {conn, session} = messages(token, @model)
    assert counter("ixway_gateway_stream_keepalives_total", labels) == commits + 1

    assert conn.status == 200
    # Eight reasoning deltas 40 ms apart: ~320 ms with no visible output.
    {comments, rest} = opening(conn.resp_body)
    assert comments >= 3
    assert rest == ""
    assert conn.resp_body =~ "event: message_stop"

    row = settled(session)
    assert row.status == "ok"
    assert row.usage["output_tokens"] == 9
  end

  test "an upstream that queues before its status line is kept alive too", %{token: token} do
    {conn, session} = messages(token, "llama-queued")

    assert conn.status == 200
    {comments, ""} = opening(conn.resp_body)
    assert comments >= 3
    assert conn.resp_body =~ "event: message_stop"
    assert settled(session).status == "ok"
  end
end
