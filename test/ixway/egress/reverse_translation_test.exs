defmodule Ixway.Egress.ReverseTranslationTest do
  @moduledoc """
  OpenAI-dialect client, Anthropic-dialect backend — the mirror of the
  translation the gateway shipped with.

  Until this existed, an OpenAI client could only reach OpenAI-dialect
  backends, so half the routing table was invisible to it: an operator could
  declare a perfectly good Anthropic backend and watch OpenAI clients 404 past
  it. The combination was reported honestly rather than half-served, which is
  better than breaking, but it is not the same as working.

  What has to hold: the client sees its *own* wire — `chat.completion` objects,
  `chat.completion.chunk` frames terminated by `[DONE]`, and OpenAI-shaped
  errors — while the ledger records the same normalized usage either
  direction, because a client's choice of dialect must not move the invoice.

  Provider identity is separate from dialect now, so this path executes through
  ReqLLM's native Anthropic provider. The local stub therefore exercises the
  real Anthropic decoder and yields authoritative usage; the older forced
  OpenAI-compatible transport could not extract usage from these bytes and
  left the same request UNPRICED.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Egress.OpenAIChunkEncoder
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  @model "claude-reverse-translate"

  setup do
    on_exit(fn -> Observe.sync() end)

    anthropic = StubProvider.start([])
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "anthropic-only",
          # A local logical provider can serve Anthropic wire while translated
          # OpenAI calls use the Anthropic ReqLLM adapter for that endpoint.
          provider: :ollama,
          transport_provider: :anthropic,
          dialect: :anthropic,
          engine: :cloud,
          base_url: anthropic,
          auth: {:api_key, "test-key"},
          models: [@model],
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} = Keys.create_key(%{name: "rev-#{System.unique_integer([:positive])}"})
    %{token: token}
  end

  defp completions(token, opts) do
    body =
      Jason.encode!(%{
        "model" => @model,
        "messages" => [%{"role" => "user", "content" => "hi"}],
        "stream" => Keyword.get(opts, :stream, false)
      })

    conn(:post, "/v1/chat/completions", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> then(fn c ->
      case Keyword.get(opts, :session) do
        nil -> c
        session -> put_req_header(c, "x-ixway-session-id", session)
      end
    end)
    |> Gateway.call([])
  end

  test "a non-streaming reply comes back as an OpenAI completion", %{token: token} do
    conn = completions(token, [])

    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)

    assert body["object"] == "chat.completion"
    assert String.starts_with?(body["id"], "chatcmpl-")
    # The requested model is echoed, not the served one.
    assert body["model"] == @model
    assert [%{"index" => 0, "message" => message, "finish_reason" => reason}] = body["choices"]
    assert message["role"] == "assistant"
    assert reason in ~w(stop length tool_calls content_filter)

    # No Anthropic structure leaks through.
    refute Map.has_key?(body, "content")
    refute Map.has_key?(body, "stop_reason")
  end

  test "a streamed reply is OpenAI chunks terminated by [DONE]", %{token: token} do
    conn = completions(token, stream: true)

    assert conn.status == 200
    assert conn.resp_body =~ "chat.completion.chunk"

    # Every OpenAI SDK loops until this exact line; without it the client hangs
    # until its own timeout instead of finishing.
    assert String.ends_with?(conn.resp_body, OpenAIChunkEncoder.done_sentinel())

    # OpenAI SSE is data:-only — an event: line is rejected by some parsers.
    refute conn.resp_body =~ "event:"
    refute conn.resp_body =~ "message_start"

    frames =
      conn.resp_body
      |> String.split("\n\n", trim: true)
      |> Enum.map(&String.replace_prefix(&1, "data: ", ""))
      |> Enum.reject(&(&1 == "[DONE]"))
      |> Enum.map(&Jason.decode!/1)

    assert Enum.all?(frames, &(&1["object"] == "chat.completion.chunk"))
    # The stream opens by declaring the role, as a real OpenAI stream does.
    assert get_in(hd(frames), ["choices", Access.at(0), "delta", "role"]) == "assistant"
    # Exactly one frame carries a terminal finish_reason.
    finished = Enum.filter(frames, &get_in(&1, ["choices", Access.at(0), "finish_reason"]))
    assert length(finished) == 1
  end

  test "the ledger records the translation and real usage", %{token: token} do
    session = "reverse-#{System.unique_integer([:positive])}"
    assert completions(token, session: session).status == 200

    Observe.sync()
    row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)

    assert row.ingress_dialect == "openai_chat"
    assert row.egress_path == "req_llm"
    assert row.backend_id == "anthropic-only"

    assert %{
             "input_tokens" => 472,
             "output_tokens" => 89,
             "cache_read_tokens" => 1800,
             "cache_write_tokens" => 0,
             "cache_write_5m_tokens" => nil,
             "cache_write_1h_tokens" => nil,
             "reasoning_tokens" => 0,
             "usage_complete" => true,
             "input_includes_cached" => false
           } = row.usage

    # The fixture model has no seeded rate; measured usage and catalog pricing
    # are independent truths, so this remains honestly UNPRICED rather than
    # inventing a zero.
    assert row.unpriced
    assert is_nil(row.cost_usd)
  end
end
