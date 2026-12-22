defmodule Ixway.Observe.SettlementTest do
  @moduledoc """
  Settlement parses each captured response body exactly once: the
  SSE event list is produced in `prepare/1` and shared between usage
  extraction and the response block walk. These tests pin what that sharing
  must preserve — the usage the ledger recorded live, and block output
  identical to the byte-taking replay path — against the real corpus.

  `prepare/1` reads the gateway Registry and pricing ETS tables. Async is
  still safe: every module that reloads either (`Registry.reload/0`,
  `Pricing.Table.refresh/0` and friends) is `async: false`, and sync modules
  never overlap the async phase — so during these tests both tables hold
  boot state. Re-check if a reloading module ever goes async.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.{Blocks, Envelope, Replay, Settlement}
  alias Ixway.Security.Credentials
  alias Ixway.SessionFixture

  @session "cc-2.1.332-subagent-compaction"

  test "Responses failure objects and data-only SSE errors preserve error and wire status" do
    exchange = SessionFixture.exchange(@session, 3)
    error = %{"code" => "server_error", "message" => "provider failed"}

    for {stream, body} <- [
          {true, "data: " <> Jason.encode!(%{"type" => "error", "error" => error}) <> "\n\n"},
          {false, Jason.encode!(%{"status" => "failed", "error" => error, "output" => []})}
        ] do
      result =
        Settlement.prepare(
          envelope(exchange,
            ingress_dialect: :responses,
            stream: stream,
            response_body: body,
            http_status: 200
          )
        )

      assert result.fields.status == "upstream_error"
      assert result.fields.http_status == 200
      assert result.fields.error["message"] == "provider failed"
      assert result.fields.error["code"] == "server_error"

      cancelled =
        Settlement.prepare(
          envelope(exchange,
            ingress_dialect: :responses,
            stream: stream,
            response_body: body,
            http_status: 200,
            status: :client_cancelled
          )
        )

      assert cancelled.fields.status == "client_cancelled"
    end
  end

  defp envelope(exchange, overrides) do
    struct!(
      %Envelope{
        ingress_dialect: :anthropic,
        method: "POST",
        path: "/v1/messages",
        requested_at: ~U[2026-08-05 00:00:00Z],
        status: :ok,
        http_status: exchange.meta["http_status"],
        stream: exchange.meta["stream"],
        requested_model: exchange.request["model"],
        resolved_model: exchange.request["model"],
        request_body: Jason.encode!(exchange.request),
        response_body: exchange.response
      },
      overrides
    )
  end

  describe "a streamed passthrough settlement" do
    test "extracts the usage the ledger recorded live" do
      exchange = SessionFixture.exchange(@session, 6)

      settlement = Settlement.prepare(envelope(exchange, []))

      assert Map.drop(settlement.usage, ["billing_iterations"]) ==
               Map.put(exchange.meta["usage"], "usage_complete", true)

      # 2.1.332 streams no `iterations` array; replay_test covers the
      # normalization with a synthetic stream.
      refute Map.has_key?(settlement.usage, "billing_iterations")

      # Concrete values, so a broken merge cannot pass as an agreeing nil.
      assert settlement.usage["output_tokens"] == 99
      assert settlement.usage["reasoning_tokens"] == 16
      assert settlement.fields.usage == settlement.usage
    end

    test "walks the same response blocks the byte-taking replay derives" do
      exchange = SessionFixture.exchange(@session, 3)

      settlement = Settlement.prepare(envelope(exchange, []))

      {:ok, replayed} =
        Replay.response(exchange.response, :anthropic, stream: true, http_status: 200)

      assert settlement.response_blocks != []
      assert settlement.response_blocks == Blocks.walk_response(replayed.blocks)
    end
  end

  describe "a translation-path settlement (usage_override)" do
    test "keeps the authoritative override untouched and still walks the blocks" do
      exchange = SessionFixture.exchange(@session, 3)
      override = %{"input_tokens" => 11, "output_tokens" => 22}

      settlement =
        Settlement.prepare(envelope(exchange, usage_override: override, egress_path: :req_llm))

      assert settlement.usage == override
      assert settlement.usage_json == override
      assert settlement.response_blocks != []
    end
  end

  describe "interrupted Anthropic usage" do
    test "opening zeros are retained as evidence but cannot settle as free output" do
      exchange = SessionFixture.exchange(@session, 3)

      body = """
      event: message_start
      data: {"type":"message_start","message":{"usage":{"input_tokens":0,"output_tokens":0}}}

      event: content_block_start
      data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

      event: content_block_delta
      data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"generation began"}}

      """

      settlement =
        Settlement.prepare(
          envelope(exchange, response_body: body, status: :client_cancelled, interrupted: true)
        )

      assert settlement.usage_json == %{"input_tokens" => 0, "output_tokens" => 0}
      refute settlement.usage["usage_complete"]
      assert settlement.usage["output_tokens"] == nil
      assert settlement.fields.cost_usd == nil
      assert settlement.fields.unpriced
      assert settlement.fields.interrupted
      assert settlement.response_blocks != []
    end

    test "a disconnect after final usage preserves the completed counts" do
      exchange = SessionFixture.exchange(@session, 6)

      settlement =
        Settlement.prepare(envelope(exchange, status: :client_cancelled, interrupted: true))

      assert settlement.usage["usage_complete"]
      assert settlement.usage["output_tokens"] == 99
      assert settlement.fields.interrupted
    end
  end

  describe "an extraction-key settlement (ADR-0030)" do
    test "carries the key's role into classification" do
      # The role rides the ETS-warmed key struct already on the envelope —
      # settlement hands it to the classifier, so the class is structural and
      # no prompt text is read (the iron rule's first half).
      exchange = SessionFixture.exchange(@session, 3)
      key = %Ixway.Gateway.Key{id: Ecto.UUID.generate(), role: "extraction"}

      settlement = Settlement.prepare(envelope(exchange, key: key))

      assert settlement.fields.request_class == "ixway_extraction"
      assert settlement.fields.class_method == "key_role"
      assert settlement.fields.in_thread == false
    end

    test "an ordinary client key classifies exactly as before" do
      exchange = SessionFixture.exchange(@session, 3)
      key = %Ixway.Gateway.Key{id: Ecto.UUID.generate()}

      settlement = Settlement.prepare(envelope(exchange, key: key))

      assert settlement.fields.request_class == "main"
      assert settlement.fields.in_thread == true
    end
  end

  describe "a non-streamed error settlement" do
    test "yields nil usage — never a silent zero — and no response blocks" do
      # Exchange 1 is a real 429: non-streamed, error envelope body.
      exchange = SessionFixture.exchange(@session, 1)

      settlement = Settlement.prepare(envelope(exchange, []))

      assert exchange.meta["http_status"] == 429
      assert settlement.usage == nil
      assert settlement.usage_json == nil
      assert settlement.response_blocks == []
    end

    test "removes request credentials from structured error details" do
      exchange = SessionFixture.exchange(@session, 1)
      secret = "provider_test_settlement_sentinel_48a01"

      settlement =
        Settlement.prepare(
          envelope(exchange,
            request_headers: [{"x-api-key", secret}],
            error: %{
              "type" => "upstream_error",
              "message" => "provider rejected x-api-key: #{secret}"
            }
          )
        )

      rendered = inspect(settlement.fields.error)
      refute rendered =~ secret
      assert rendered =~ "[REDACTED]"
    end
  end

  describe "the hash and the capture must read the same bytes" do
    # The bug this pins: settlement hashed the wire bytes while the writer
    # stored a *redacted* capture, so accretion — which re-walks the capture —
    # derived a hash settlement had never written and the
    # `message_blocks -> content_blocks` foreign key refused the insert. One
    # such block stopped a whole session accreting, because every later
    # request replays it.
    defp redactable_envelope(text) do
      body = %{
        "model" => "claude-opus-5",
        "messages" => [%{"role" => "user", "content" => text}]
      }

      %Envelope{
        ingress_dialect: :anthropic,
        method: "POST",
        path: "/v1/messages",
        requested_at: ~U[2026-08-05 00:00:00Z],
        status: :ok,
        http_status: 200,
        stream: false,
        requested_model: "claude-opus-5",
        resolved_model: "claude-opus-5",
        request_body: Jason.encode!(body),
        response_body: ~s({"content":[{"type":"text","text":"ok"}]})
      }
    end

    test "a block carrying a credential hashes as the capture will store it" do
      envelope =
        redactable_envelope(
          "here is the bearer sk-ant-abcdefghijklmnopqrstuvwxyz0123456789 for you"
        )

      settlement = Settlement.prepare(envelope)

      # Exactly what `Writer.maybe_capture/2` persists, and therefore exactly
      # what `Accretion.walk_message/1` will re-hash.
      stored_hashes =
        envelope.request_body
        |> Credentials.redact_text([])
        |> Jason.decode!()
        |> Blocks.walk()
        |> Enum.map(& &1.hash)

      assert stored_hashes != []
      assert Enum.map(settlement.blocks, & &1.hash) == stored_hashes
    end

    test "a body with nothing to redact is unaffected" do
      envelope = redactable_envelope("an ordinary sentence with no credential in it")

      settlement = Settlement.prepare(envelope)

      untouched =
        envelope.request_body |> Jason.decode!() |> Blocks.walk() |> Enum.map(& &1.hash)

      assert Enum.map(settlement.blocks, & &1.hash) == untouched
    end
  end

  describe "redaction of ordinary prose" do
    test "the word following \"bearer\" in prose is not mistaken for a token" do
      # The live trigger: on real coding-agent traffic this regex rewrote the
      # English phrase in documentation — "resolve the bearer token to a
      # virtual key" — which both corrupted stored content and, before the
      # fix above, broke accretion for the session that said it.
      prose = "resolve the bearer token to a virtual key"

      assert Credentials.redact_text(prose, []) == prose
    end

    test "an actual bearer credential is still redacted" do
      assert Credentials.redact_text(
               "authorization: bearer sk-ant-abcdefghijklmnopqrstuvwxyz01",
               []
             ) =~
               "[REDACTED]"

      refute Credentials.redact_text("bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.e30.sig", []) =~
               "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"
    end
  end
end
