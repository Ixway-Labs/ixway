defmodule Ixway.Observe.BodyCredentialsStorageTest do
  @moduledoc """
  Credentials a request carries in its **body** — not its headers — must not
  reach storage when capture is on.

  The Anthropic Messages API configures a remote MCP server with a request
  level `mcp_servers[].authorization_token`, and the OpenAI Responses API an
  `mcp` tool with `authorization` and arbitrary `headers`. Header redaction
  never saw these, and neither section is one the block walk reads, so the raw
  capture was the only store — and it kept them verbatim.

  The test settles each request through the real writer with capture on and
  then searches every textual, JSON and binary column in the database, the
  decoded capture bodies, and the log, for each fake token.
  """

  use Ixway.DataCase, async: false

  import ExUnit.CaptureLog

  alias Ixway.Observe

  alias Ixway.Observe.{
    Blocks,
    CaptureBody,
    Envelope,
    Progress,
    RawCapture,
    RequestRecord,
    Settlement,
    Writer
  }

  @anthropic_token "FAKE-anthropic-mcp-token-0001-not-a-real-credential"
  @anthropic_userinfo "FAKE-anthropic-userinfo-0005"
  @responses_authorization "FAKE-responses-mcp-authorization-0002"
  @responses_header "FAKE-responses-mcp-header-0003"
  @responses_bearer "FAKE-responses-mcp-bearer-0004-not-real"
  @responses_query "FAKE-responses-query-key-0006"

  @tokens [
    @anthropic_token,
    @anthropic_userinfo,
    @responses_authorization,
    @responses_header,
    @responses_bearer,
    @responses_query
  ]

  setup do
    on_exit(&Observe.sync/0)
    gateway = Application.get_env(:ixway, Ixway.Gateway, [])
    on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway, gateway) end)
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(gateway, :raw_capture, true))
    :ok
  end

  test "no body-carried MCP credential reaches any store, the log, or a block" do
    settlements = [
      Settlement.prepare(anthropic_envelope()),
      Settlement.prepare(responses_envelope())
    ]

    log =
      capture_log(fn ->
        Enum.each(settlements, fn _settlement -> Progress.accept() end)
        assert :ok = Writer.commit(settlements)
      end)

    keys = Enum.map(settlements, & &1.fields.idempotency_key)

    captures =
      Repo.all(
        from c in RawCapture,
          join: r in RequestRecord,
          on: r.id == c.gateway_request_id,
          where: r.idempotency_key in ^keys,
          select: c
      )

    assert length(captures) == 2

    decoded =
      Enum.flat_map(captures, fn capture ->
        [
          {"raw_captures request body", CaptureBody.request_body(capture)},
          {"raw_captures forwarded body", CaptureBody.forwarded_body(capture)},
          {"raw_captures response body", CaptureBody.response_body(capture)},
          {"raw_captures headers", inspect(capture.request_headers)}
        ]
      end)

    in_memory =
      Enum.flat_map(settlements, fn settlement ->
        [
          {"settlement blocks", inspect(settlement.blocks ++ settlement.response_blocks)},
          {"settlement fields", inspect(settlement.fields)},
          {"ephemeral turn", inspect(settlement.ephemeral_turn)},
          {"routing handoff", inspect(settlement.routing_handoff)}
        ]
      end)

    leaks =
      for token <- @tokens,
          {where, text} <- decoded ++ in_memory ++ [{"log", log}],
          is_binary(text) and String.contains?(text, token),
          do: {token, where}

    column_leaks = for token <- @tokens, where <- columns_containing(token), do: {token, where}

    assert leaks ++ column_leaks == []

    # The capture still says a credential was there, and still parses.
    for capture <- captures do
      body = CaptureBody.request_body(capture)
      assert body =~ "[REDACTED:fp:"
      assert {:ok, _decoded} = Jason.decode(body)
    end
  end

  test "the credential fields are redacted in place and nothing else changes" do
    envelope = anthropic_envelope()
    settlement = Settlement.prepare(envelope)

    original = Jason.decode!(envelope.request_body)
    stored = Jason.decode!(settlement.envelope.request_body)

    [server] = stored["mcp_servers"]
    assert server["authorization_token"] =~ ~r/^\[REDACTED:fp:[0-9a-f]{12}\]$/
    assert server["url"] =~ ~r"^https://\[REDACTED:fp:[0-9a-f]{12}\]@mcp\.example\.test/sse$"
    assert server["name"] == "fake-server"

    assert Map.delete(stored, "mcp_servers") == Map.delete(original, "mcp_servers")

    # Neither section is walked, so the request's block identity is the one
    # the unredacted body would have had.
    assert Enum.map(settlement.blocks, & &1.hash) ==
             original |> Blocks.walk() |> Enum.map(& &1.hash)
  end

  test "the forwarded bytes are not the stored bytes: settlement never touches the wire copy" do
    envelope = anthropic_envelope()
    wire = envelope.request_body
    _settlement = Settlement.prepare(envelope)

    # `prepare/1` is pure over its envelope; the gateway already sent these.
    assert envelope.request_body == wire
    assert wire =~ @anthropic_token
  end

  test "identity is the same whether or not capture is retained" do
    capture_on = Settlement.prepare(responses_envelope())

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(Application.get_env(:ixway, Ixway.Gateway, []), :raw_capture, false)
    )

    capture_off = Settlement.prepare(responses_envelope())

    assert capture_on.envelope.request_body == capture_off.envelope.request_body
    assert Enum.map(capture_on.blocks, & &1.hash) == Enum.map(capture_off.blocks, & &1.hash)
  end

  # ADR-0295 reads the provider's answer from the same response bytes this
  # redaction rewrites. A request that carries a body credential must still
  # record what the provider reported, and the credential must still reach
  # no store. Every reported value differs from what was dispatched, so a
  # reader defaulting from `resolved_model` cannot pass.
  test "a request carrying a body credential records what the provider reported" do
    anthropic =
      anthropic_envelope(
        response_body:
          Jason.encode!(%{
            "id" => "msg_fake_reported_0001",
            "type" => "message",
            "role" => "assistant",
            "model" => "claude-opus-5-20261101",
            "content" => [%{"type" => "text", "text" => "ok"}],
            "usage" => %{
              "input_tokens" => 10,
              "output_tokens" => 5,
              "service_tier" => "standard"
            }
          })
      )

    responses =
      responses_envelope(fn response ->
        Map.merge(response, %{
          "id" => "resp_fake_reported_0002",
          "model" => "gpt-5.5-2026-11-20",
          "service_tier" => "default",
          "conversation" => %{"id" => "conv_fake_reported_0003"}
        })
      end)

    settlements = Enum.map([anthropic, responses], &Settlement.prepare/1)

    Enum.each(settlements, fn _settlement -> Progress.accept() end)
    assert :ok = Writer.commit(settlements)

    keys = Enum.map(settlements, & &1.fields.idempotency_key)

    reported =
      Repo.all(
        from r in RequestRecord,
          where: r.idempotency_key in ^keys,
          order_by: r.served_response_id,
          select:
            {r.served_model, r.served_source, r.served_response_id, r.served_service_tier,
             r.provider_conversation_id}
      )

    assert reported == [
             {"claude-opus-5-20261101", "response", "msg_fake_reported_0001", "standard", nil},
             {"gpt-5.5-2026-11-20", "response", "resp_fake_reported_0002", "default",
              "conv_fake_reported_0003"}
           ]

    # The stored bytes the reader parsed are the redacted ones.
    for settlement <- settlements do
      stored = [
        settlement.envelope.request_body,
        settlement.envelope.response_body,
        settlement.envelope.shape[:forwarded_body]
      ]

      assert Enum.any?(stored, &(is_binary(&1) and &1 =~ "[REDACTED:fp:"))
      for token <- @tokens, text <- stored, is_binary(text), do: refute(text =~ token)
    end

    assert Enum.flat_map(@tokens, &columns_containing/1) == []
  end

  defp anthropic_envelope(overrides \\ []) do
    body =
      Jason.encode!(%{
        "model" => "claude-opus-5",
        "max_tokens" => 64,
        "mcp_servers" => [
          %{
            "type" => "url",
            "url" => "https://fakeuser:#{@anthropic_userinfo}@mcp.example.test/sse",
            "name" => "fake-server",
            "authorization_token" => @anthropic_token
          }
        ],
        "tools" => [%{"type" => "mcp_toolset", "mcp_server_name" => "fake-server"}],
        "messages" => [%{"role" => "user", "content" => "list my fake things"}]
      })

    envelope(:anthropic, "/v1/messages", body,
      response_body:
        ~s({"content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":10,"output_tokens":5}}),
      # A shaped request stores the upstream copy too.
      shape: %{forwarded_body: String.replace(body, "list my", "list all my")}
    )
    |> struct!(overrides)
  end

  defp responses_envelope(respond \\ & &1) do
    tool = %{
      "type" => "mcp",
      "server_label" => "fake",
      "server_url" => "https://mcp.example.test/mcp?api_key=#{@responses_query}&region=eu",
      "authorization" => @responses_authorization,
      "headers" => %{
        "X-Fake-Token" => @responses_header,
        "Authorization" => "Bearer #{@responses_bearer}"
      },
      "require_approval" => "never"
    }

    body =
      Jason.encode!(%{
        "model" => "gpt-5.5",
        "tools" => [tool],
        "input" => [%{"role" => "user", "content" => "list my fake things"}]
      })

    # The response object restates the request's tools; defensive, since the
    # provider is not obliged to drop the credential fields from it.
    response =
      %{
        "object" => "response",
        "status" => "completed",
        "tools" => [tool],
        "output" => [
          %{
            "type" => "message",
            "role" => "assistant",
            "content" => [%{"type" => "output_text", "text" => "ok"}]
          }
        ],
        "usage" => %{"input_tokens" => 10, "output_tokens" => 5, "total_tokens" => 15}
      }
      |> respond.()
      |> Jason.encode!()

    envelope(:responses, "/v1/responses", body, response_body: response)
  end

  defp envelope(dialect, path, body, overrides) do
    struct!(
      %Envelope{
        ingress_dialect: dialect,
        method: "POST",
        path: path,
        requested_at: DateTime.add(DateTime.utc_now(), -1, :second),
        completed_at: DateTime.utc_now(),
        status: :ok,
        http_status: 200,
        stream: false,
        session: %{
          id: "body-credentials-#{System.unique_integer([:positive])}",
          agent_id: nil,
          parent: nil,
          source: "client_header"
        },
        request_headers: [{"content-type", "application/json"}],
        request_body: body,
        requested_model: "body-credentials-model",
        resolved_model: "body-credentials-model",
        backend_id: "b",
        egress_path: :passthrough
      },
      overrides
    )
  end

  # Every column a stored byte could land in, searched for the token. Binary
  # columns are searched as bytes; text and JSON as text.
  defp columns_containing(token) do
    %{rows: columns} =
      Repo.query!("""
      SELECT table_name, column_name, data_type
      FROM information_schema.columns c
      JOIN information_schema.tables t USING (table_schema, table_name)
      WHERE c.table_schema = 'public'
        AND t.table_type = 'BASE TABLE'
        AND data_type IN ('text', 'character varying', 'json', 'jsonb', 'bytea', 'ARRAY')
      """)

    for [table, column, type] <- columns, found?(table, column, type, token) do
      "#{table}.#{column}"
    end
  end

  defp found?(table, column, "bytea", token) do
    exists?(~s{SELECT 1 FROM "#{table}" WHERE position($1::bytea in "#{column}") > 0 LIMIT 1}, [
      token
    ])
  end

  defp found?(table, column, _type, token) do
    exists?(~s{SELECT 1 FROM "#{table}" WHERE strpos("#{column}"::text, $1) > 0 LIMIT 1}, [
      token
    ])
  end

  defp exists?(sql, params), do: Repo.query!(sql, params).num_rows > 0
end
