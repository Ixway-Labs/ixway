defmodule Ixway.Observe.ReplayTest do
  @moduledoc """
  Reassembling a response from the bytes we captured.

  Raw capture is the source of truth and every derived table is re-derivable
  from it. Nothing enforced that until now: the original buffer extracted
  *usage* from a captured body and threw the content away, so the output side
  of attribution — which blocks the model actually produced, and how long each
  one is — had no way to exist.

  This is the substrate for that. It runs against the real redacted corpus
  rather than hand-written SSE, because the wire format churns per release and
  a hand-written fixture only proves the parser agrees with whoever wrote it.

  The load-bearing assertion is the usage cross-check: what replay derives from
  the captured bytes has to equal what the ledger recorded live. If those ever
  disagree, "re-derivable by replay" is a claim rather than a property.
  """

  use ExUnit.Case, async: true

  alias Ixway.Dialect.SSE
  alias Ixway.Observe.Replay
  alias Ixway.SessionFixture

  @session "cc-2.1.332-subagent-compaction"

  defp replay(seq) do
    exchange = SessionFixture.exchange(@session, seq)

    {:ok, response} =
      Replay.response(exchange.response, :anthropic, stream: exchange.meta["stream"])

    {response, exchange}
  end

  describe "a streamed response with thinking and a tool call" do
    test "assembles the blocks in wire order" do
      {response, _exchange} = replay(6)

      assert [thinking, tool_use] = response.blocks
      assert thinking["type"] == "thinking"
      assert tool_use["type"] == "tool_use"
    end

    test "keeps the thinking signature, and the omitted thinking text stays empty" do
      {response, _exchange} = replay(6)
      [thinking | _rest] = response.blocks

      # A known trap, live in the corpus: this request asked for
      # `thinking: {"type": "adaptive"}` with `output_config.effort`, and every
      # `thinking_delta` on the wire carries an EMPTY string while usage bills
      # 16 thinking tokens. Attribution must therefore take the thinking split
      # from `output_tokens_details`, never by measuring visible text — an
      # estimator would price this block at zero.
      assert thinking["thinking"] == ""
      assert response.usage["reasoning_tokens"] == 16

      # Claude Code 2.1.332's stream carries no `iterations` array, so there
      # is nothing to normalize into billing iterations.
      refute Map.has_key?(response.usage, "billing_iterations")

      # The signature does stream, and it is what proves the block was real.
      assert String.length(thinking["signature"]) > 100
    end

    test "accumulates input_json_delta into a decoded tool input" do
      {response, _exchange} = replay(6)
      [_thinking, tool_use] = response.blocks

      # The wire seeds `input` as {} and streams the JSON as string fragments.
      # Leaving it as a fragment string would make every tool call's input
      # unreadable to attribution and to the inspector.
      assert tool_use["name"] == "Bash"
      assert tool_use["id"] == "toolu_01AxdecPD3hZyo45wYdkHrkK"
      assert is_map(tool_use["input"])
      assert map_size(tool_use["input"]) > 0
    end

    test "carries the message identity and the served model" do
      {response, _exchange} = replay(6)

      assert response.id == "msg_011ChsGjvseg1tVt3hHGuYYk"
      assert response.model == "claude-opus-5-5"
      assert response.role == "assistant"
    end

    test "takes stop_reason from message_delta" do
      {response, _exchange} = replay(6)

      assert response.stop_reason == "tool_use"
      refute response.interrupted
    end
  end

  describe "usage" do
    test "replayed usage equals what the ledger recorded live" do
      # This is the re-derivability claim, asserted rather than assumed.
      for seq <- [3, 6, 15] do
        {response, exchange} = replay(seq)

        assert Map.drop(response.usage, ["billing_iterations"]) ==
                 Map.put(exchange.meta["usage"], "usage_complete", true),
               "replayed usage diverged from the recorded ledger row at exchange #{seq}"
      end
    end

    test "merges last-wins across events" do
      {response, _exchange} = replay(6)

      # message_start reports output_tokens: 8; the final message_delta reports
      # 99. Last-wins is load-bearing — first-wins would under-bill every
      # streamed request by the whole generation.
      assert response.usage["output_tokens"] == 99
      assert response.usage["reasoning_tokens"] == 16
      assert response.usage["cache_write_5m_tokens"] == 9_151
    end
  end

  describe "a text-only response" do
    test "concatenates text deltas into one block" do
      {response, _exchange} = replay(11)

      assert [%{"type" => "text", "text" => text}] = response.blocks
      assert String.length(text) > 50
      assert response.stop_reason == "end_turn"
    end
  end

  describe "degenerate and hostile input" do
    test "an error response carries no blocks and no usage" do
      # Exchange 1 is a real 429 — non-streamed, and the body is an error
      # envelope rather than a message.
      {response, exchange} = replay(1)

      assert exchange.meta["http_status"] == 429
      assert response.blocks == []
      assert response.usage == nil
    end

    test "a stream cut before message_stop is flagged interrupted" do
      exchange = SessionFixture.exchange(@session, 11)
      truncated = String.replace(exchange.response, ~r/event: message_stop.*/s, "")

      {:ok, response} = Replay.response(truncated, :anthropic, stream: true)

      # The waste report prices interrupted streams, so losing this
      # flag loses the money. The prefix graph also refuses interrupted
      # requests as parents — differencing against one would dump the child's
      # entire total_input onto the suffix.
      assert response.interrupted
    end

    test "unknown events and unparseable frames are carried, never raised on" do
      # The open-list rule: this format is verified
      # against exactly one client build. An unrecognized event must not take
      # down ingestion for every request behind it.
      exchange = SessionFixture.exchange(@session, 11)

      hostile =
        ~s(event: some_future_event\ndata: {"type":"some_future_event"}\n\n) <>
          ~s(event: content_block_delta\ndata: not json at all\n\n) <>
          exchange.response

      assert {:ok, response} = Replay.response(hostile, :anthropic, stream: true)
      assert [%{"type" => "text"}] = response.blocks
    end

    test "an empty body replays as an empty response rather than an error" do
      assert {:ok, response} = Replay.response(nil, :anthropic, stream: false)
      assert response.blocks == []
      assert response.usage == nil
      assert response.interrupted
    end
  end

  describe "response_from_events/3" do
    # The events entry point exists so settlement can parse a captured body
    # exactly once. It must produce the same Response the
    # byte-taking entry point does, or replay's guarantees fork by call site.

    test "assembles identically to the byte-taking entry point on the corpus" do
      exchange = SessionFixture.exchange(@session, 6)
      {:ok, from_bytes} = Replay.response(exchange.response, :anthropic, stream: true)

      {:ok, from_events} =
        exchange.response
        |> SSE.parse_json()
        |> Replay.response_from_events(:anthropic)

      assert from_events == from_bytes
      assert from_events.usage["output_tokens"] == 99
    end

    test "a caller-resolved usage pair is taken as-is, never re-extracted" do
      exchange = SessionFixture.exchange(@session, 6)
      override = %{"input_tokens" => 11, "output_tokens" => 22}

      {:ok, response} =
        exchange.response
        |> SSE.parse_json()
        |> Replay.response_from_events(:anthropic, usage: {override, override})

      assert response.usage == override
      assert response.usage_json == override
      # Assembly is unaffected: the blocks still come from the events.
      assert [%{"type" => "thinking"}, %{"type" => "tool_use"}] = response.blocks
    end

    test "an error status suppresses usage but still assembles the blocks" do
      exchange = SessionFixture.exchange(@session, 11)

      {:ok, response} =
        exchange.response
        |> SSE.parse_json()
        |> Replay.response_from_events(:anthropic, http_status: 429)

      assert response.usage == nil
      assert [%{"type" => "text"}] = response.blocks
    end
  end

  describe "the subagent branch of the corpus" do
    test "replays as its own message sequence" do
      # Subagent traffic is a separate prefix chain. It has to replay
      # exactly like main-loop traffic — no special casing — or the
      # lineage work inherits a parser fork.
      {response, exchange} = replay(5)

      assert exchange.meta["agent_id"]
      assert response.blocks != []

      assert Map.drop(response.usage, ["billing_iterations"]) ==
               Map.put(exchange.meta["usage"], "usage_complete", true)

      refute Map.has_key?(response.usage, "billing_iterations")
    end
  end

  describe "billing iterations" do
    # The 2.1.332 corpus streams no `usage.iterations` array (2.1.220 did), so
    # the normalization is covered by a small synthetic stream.
    test "an iterations array on the final usage becomes billing_iterations" do
      stream =
        sse("message_start", %{
          "type" => "message_start",
          "message" => %{
            "id" => "msg_synthetic",
            "role" => "assistant",
            "model" => "claude-sonnet-5",
            "content" => [],
            "usage" => %{"input_tokens" => 2, "output_tokens" => 3}
          }
        }) <>
          sse("message_delta", %{
            "type" => "message_delta",
            "delta" => %{"stop_reason" => "end_turn"},
            "usage" => %{
              "input_tokens" => 2,
              "output_tokens" => 666,
              "iterations" => [
                %{"type" => "message", "input_tokens" => 2, "output_tokens" => 666}
              ]
            }
          }) <> sse("message_stop", %{"type" => "message_stop"})

      {:ok, response} = Replay.response(stream, :anthropic, stream: true)

      assert response.usage["output_tokens"] == 666

      assert [%{"iteration_type" => "message", "input_tokens" => 2, "output_tokens" => 666}] =
               response.usage["billing_iterations"]
    end

    defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"
  end
end
