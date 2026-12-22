defmodule Ixway.Observe.SettlementRequestDecodeTest do
  @moduledoc """
  The request decoder reads Settlement's protected envelope (ADR-0076).
  Compare its whole counted walk and ledger block fields with Jason on those
  exact bytes, including the real corpus and each input dialect. Response
  parsing, usage and pricing retain their separate SettlementTest regressions.

  Like SettlementTest, this only reads the boot-warmed Registry and pricing
  tables; modules that reload those tables remain synchronous.
  """

  use ExUnit.Case, async: true

  alias Ixway.Gateway.Key
  alias Ixway.Observe.{Blocks, Classify, Envelope, Settlement}
  alias Ixway.Observe.Blocks.Store

  @fixture_root Path.expand("../../support/fixtures", __DIR__)
  @request_id "a5681d77-ae37-4e29-a229-a86a9e96ac2c"
  @key_id "ef1e009e-ec30-48a3-9230-d07c1282fd24"
  @block_fields ~w(first_block_hash block_count prefix_visible_block_count
                   visible_sequence_hash block_hash_version tools_fingerprint
                   system_fingerprint)a

  test "undecodable requests still prepare ledger fields with an unknown message count" do
    bodies = [
      nil,
      "",
      " ",
      "null",
      "true",
      "12",
      ~S("text"),
      "[]",
      ~S([{"messages":[]}]),
      "{",
      ~S({"messages":),
      ~S({"messages":[],}),
      ~S({"messages":[]} true),
      ~S({"messages":[]}{"messages":[]}),
      ~S({"messages":[],"n":1e309}),
      ~s({"messages":[],"n":#{String.duplicate("9", 1025)}}),
      ~S({"messages":[{"role":"user","content":"\uD800"}]})
    ]

    for body <- bodies do
      settlement = body |> request_envelope() |> Settlement.prepare()

      assert settlement.blocks === []
      assert settlement.message_count === nil
      assert settlement.fields.id === Ecto.UUID.dump!(@request_id)
      assert settlement.fields.status === "ok"
      assert_matches_legacy_request(settlement)
    end
  end

  test "a valid empty input has zero messages and an empty message still counts" do
    for {body, count} <- [
          {"{}", 0},
          {~S({"messages":[]}), 0},
          {~S({"input":[]}), 0},
          {~S({"messages":[{"role":"user","content":[]}]}), 1}
        ] do
      settlement = body |> request_envelope() |> Settlement.prepare()

      assert settlement.blocks === []
      assert settlement.message_count === count
      assert_matches_legacy_request(settlement)
    end
  end

  test "the exact known header secret is protected before the counted walk and ledger hashes" do
    secret = "provider_test_settlement_sentinel_48a01"
    prose = "resolve the bearer token to a virtual key"
    text = "credential #{secret}; #{prose}; héllo 🚀 世界"

    body =
      ~s({"model":"fixture","messages":[{"role":"user","content":#{Jason.encode!(text)}}]})

    envelope = request_envelope(body, request_headers: [{"x-api-key", secret}])
    settlement = Settlement.prepare(envelope)
    protected_body = String.replace(body, secret, "[REDACTED]")

    assert envelope.request_body === body
    assert settlement.envelope.request_body === protected_body
    refute settlement.envelope.request_body =~ secret
    assert settlement.envelope.request_body =~ prose
    assert settlement.message_count === 1
    assert settlement.blocks !== Blocks.walk(Jason.decode!(body))
    assert settlement.fields.idempotency_key === Settlement.idempotency_key(settlement.envelope)
    refute settlement.fields.idempotency_key === Settlement.idempotency_key(envelope)
    assert_matches_legacy_request(settlement)
  end

  test "every raw captured request retains its whole counted walk and block ledger fields" do
    paths = Path.wildcard(Path.join(@fixture_root, "**/*.request.json"))
    assert length(paths) > 30

    for path <- paths do
      settlement = path |> File.read!() |> request_envelope() |> Settlement.prepare()

      assert settlement.blocks != [], "empty fixture walk: #{path}"
      assert_matches_legacy_request(settlement)
    end

    body = File.read!(Path.join(@fixture_root, "codex_wire/codex_turn2_request.json"))

    settlement =
      body
      |> request_envelope(ingress_dialect: :responses, path: "/v1/responses")
      |> Settlement.prepare()

    assert settlement.blocks != []
    assert settlement.message_count > 0
    assert_matches_legacy_request(settlement)
  end

  test "Chat, Responses and completions keep canonical content across native JSON values" do
    # These values belong to hashed content, so a decoder that changes a
    # number, null, escaped key or Unicode sequence cannot pass on counts alone.
    chat =
      ~S({"model":"fixture","messages":[{"role":"user","content":"héllo \ud83d\ude80 世界"},{"role":"assistant","tool_calls":[{"id":"call-1","type":"function","function":{"name":"inspect","arguments":"{\"a\":null,\"a\":false,\"n\":9007199254740993,\"zero\":-0.0,\"exponent\":1E+3}"}}]},{"role":"tool","tool_call_id":"call-1","content":"first\nsecond"}]})

    responses =
      ~S({"model":"fixture","input":[{"type":"message","role":"developer","content":"héllo \u00e9 世界"},{"type":"message","role":"user","content":[{"type":"input_text","text":"first","te\u0078t":"second"}]},{"type":"function_call","call_id":"call-1","name":"inspect","arguments":"{\"n\":5e-324,\"missing\":null}"},{"type":"function_call_output","call_id":"call-1","output":"answer 🚀"}]})

    completions =
      ~S({"model":"fixture","prompt":"<|im_start|>system\nhéllo 世界<|im_end|>\n<|im_start|>user\nfirst 🚀<|im_end|>\n<|im_start|>assistant\n","pro\u006dpt":"ignored duplicate"})

    for {body, dialect, path, count} <- [
          {chat, :openai_chat, "/v1/chat/completions", 3},
          {responses, :responses, "/v1/responses", 3},
          {completions, :openai_completions, "/v1/completions", nil}
        ] do
      settlement =
        body |> request_envelope(ingress_dialect: dialect, path: path) |> Settlement.prepare()

      assert settlement.blocks != []
      assert settlement.message_count === count
      assert_matches_legacy_request(settlement)
    end
  end

  test "numbers, null, Unicode and first duplicate keys keep their block identity" do
    for token <- [
          "0",
          "-0",
          "-0.0",
          "-0e1",
          "9007199254740993",
          "1E+3",
          "5e-324",
          "1e-999",
          "1.7976931348623157e308",
          String.duplicate("9", 1024),
          "-" <> String.duplicate("9", 1023)
        ] do
      body =
        ~s({"messages":[{"role":"assistant","content":[{"type":"tool_use","id":"call-1","name":"inspect","input":{"n":#{token},"n":7,"nullable":null,"nullable":false,"text":"héllo \\ud83d\\ude80 世界","te\\u0078t":"ignored"}}]}]})

      settlement = body |> request_envelope() |> Settlement.prepare()

      assert [%{canonical: %{"input" => input}}] = settlement.blocks
      assert input["nullable"] === nil
      assert input["text"] === "héllo 🚀 世界"
      assert settlement.message_count === 1
      assert_matches_legacy_request(settlement)
    end
  end

  test "legacy classification survives every context for decoded and undecodable bodies" do
    body =
      @fixture_root
      |> Path.join("sessions/cc-2.1.332-subagent-compaction/003.request.json")
      |> File.read!()

    contexts = [
      [],
      [session: %{id: "decoder-test", agent_id: "child", source: "client_header"}],
      [path: "/v1/messages/count_tokens"],
      [key: %Key{id: @key_id, role: "extraction"}]
    ]

    for request <- [body, nil, ~S({"messages":)], overrides <- contexts do
      settlement = request |> request_envelope(overrides) |> Settlement.prepare()
      assert_matches_legacy_request(settlement)
    end
  end

  defp request_envelope(body, overrides \\ []) do
    struct!(
      %Envelope{
        ingress_dialect: :anthropic,
        method: "POST",
        path: "/v1/messages",
        requested_at: ~U[2026-08-05 00:00:00Z],
        status: :ok,
        http_status: 200,
        stream: false,
        requested_model: "fixture",
        resolved_model: "fixture",
        request_ids: %{ours: @request_id},
        request_body: body
      },
      overrides
    )
  end

  defp assert_matches_legacy_request(settlement) do
    decoded = legacy_request(settlement.envelope.request_body)
    {blocks, count} = Blocks.walk_counted(decoded)

    assert settlement.blocks === blocks
    assert settlement.message_count === count

    block_fields = Store.request_fields(blocks)
    assert Map.take(settlement.fields, @block_fields) === block_fields

    envelope = settlement.envelope
    session = envelope.session || %{}

    verdict =
      Classify.classify(decoded, %{
        agent_id: session[:agent_id],
        path: envelope.path,
        key_role: envelope.key && envelope.key.role
      })

    assert settlement.fields.request_class === Atom.to_string(verdict.class)

    assert settlement.fields.request_subclass ===
             (verdict.subclass && Atom.to_string(verdict.subclass))

    assert settlement.fields.class_method === Atom.to_string(verdict.method)
    assert settlement.fields.class_confidence === Atom.to_string(verdict.confidence)
    assert settlement.fields.in_thread === verdict.in_thread?
  end

  defp legacy_request(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{} = decoded} -> decoded
      _undecodable -> nil
    end
  end

  defp legacy_request(nil), do: nil
end
