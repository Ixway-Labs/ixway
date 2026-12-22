defmodule Ixway.Observe.ServedLedgerTest do
  @moduledoc """
  Provider-reported serving (ADR-0295) through the writer and the capture
  backfill: values survive the insert, an unreadable value cannot refuse a
  batch, and the backfill reads captures exactly as settlement reads bytes
  while never touching a row whose hash covers the fields.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe
  alias Ixway.Observe.{Chain, Envelope, ServedBackfill, Settlement}

  @fixtures "test/support/fixtures"

  setup do
    on_exit(fn -> Observe.sync() end)
    :ok
  end

  defp envelope(session, overrides) do
    struct!(
      %Envelope{
        ingress_dialect: :openai_chat,
        method: "POST",
        path: "/v1/chat/completions",
        requested_at: DateTime.utc_now(),
        status: :ok,
        http_status: 200,
        stream: true,
        session: %{id: session, source: "client_header"},
        request_body: ~s({"model":"local-alias","messages":[]}),
        response_body:
          File.read!(Path.join(@fixtures, "openai_compatible/ollama_chat_stream.sse")),
        requested_model: "local-alias",
        resolved_model: "local-alias",
        backend_id: "b",
        egress_path: :passthrough,
        relay: %{us: 0, chunks: 1, origin: :upstream},
        completed_at: DateTime.utc_now()
      },
      overrides
    )
  end

  defp row(session) do
    %{rows: [row], columns: columns} =
      Repo.query!(
        "SELECT served_model, served_source, served_config_fingerprint, served_service_tier, served_response_id, provider_conversation_id, upstream_request_id, hash_version FROM gateway_requests WHERE session_id = $1",
        [session]
      )

    columns |> Enum.map(&String.to_atom/1) |> Enum.zip(row) |> Map.new()
  end

  test "the writer round-trips served fields, and an oversize value does not refuse the batch" do
    tag = System.unique_integer([:positive])
    good = "served-good-#{tag}"
    huge = "served-huge-#{tag}"

    oversize =
      "data: " <>
        Jason.encode!(%{
          "id" => "chatcmpl-ok",
          "model" => String.duplicate("m", 4096),
          "choices" => [
            %{"index" => 0, "delta" => %{"content" => "x"}, "finish_reason" => "stop"}
          ]
        }) <> "\n\ndata: [DONE]\n\n"

    Observe.emit(
      envelope(good,
        request_ids: %{ours: Ecto.UUID.generate(), upstream: String.duplicate("r", 4096)}
      )
    )

    Observe.emit(envelope(huge, response_body: oversize))
    Observe.sync()

    assert %{
             served_model: "NitrAI/VibeThinker-3B:latest",
             served_source: "response",
             served_config_fingerprint: "fp_ollama",
             served_service_tier: nil,
             served_response_id: "chatcmpl-163",
             upstream_request_id: nil,
             hash_version: 5
           } = row(good)

    assert %{served_source: "unreadable", served_model: nil, served_response_id: "chatcmpl-ok"} =
             row(huge)
  end

  test "the writer stores the provider's conversation id outside the hash" do
    session = "served-conversation-#{System.unique_integer([:positive])}"

    Observe.emit(
      envelope(session,
        ingress_dialect: :responses,
        path: "/v1/responses",
        stream: false,
        response_body: responses_with_conversation("conv_writer")
      )
    )

    Observe.sync()

    assert %{provider_conversation_id: "conv_writer", served_source: "response", hash_version: 5} =
             row(session)
  end

  # The captured Ollama Responses body with the conversation object OpenAI's
  # Responses API returns when a response joined a conversation.
  defp responses_with_conversation(id) do
    @fixtures
    |> Path.join("openai_compatible/ollama_responses.json")
    |> File.read!()
    |> Jason.decode!()
    |> Map.put("conversation", %{"id" => id})
    |> Jason.encode!()
  end

  describe "the capture backfill" do
    # A row as an earlier build wrote it: v4, no served columns, on a chain
    # of its own so the writer's chain is untouched.
    defp legacy_row!(overrides, capture?) do
      chain_id = "served-backfill-#{System.unique_integer([:positive])}"
      envelope = envelope(chain_id, overrides)

      fields =
        envelope
        |> Settlement.prepare()
        |> Map.fetch!(:fields)
        |> Map.merge(%{
          served_model: nil,
          served_source: nil,
          served_config_fingerprint: nil,
          served_service_tier: nil,
          served_response_id: nil,
          provider_conversation_id: nil
        })

      row =
        Map.merge(fields, %{
          chain_id: chain_id,
          chain_seq: 1,
          prev_row_hash: nil,
          hash_version: 4,
          inserted_at: DateTime.utc_now()
        })

      row = Map.put(row, :row_hash, Chain.row_hash(row, 4))
      Repo.insert_all("gateway_requests", [row])

      if capture? do
        Repo.insert_all("raw_captures", [
          %{
            id: Ecto.UUID.bingenerate(),
            gateway_request_id: row.id,
            method: "POST",
            path: envelope.path,
            request_body: envelope.request_body,
            response_body: envelope.response_body,
            chunk_timings: [],
            inserted_at: DateTime.utc_now()
          }
        ])
      end

      %{id: row.id, chain_id: chain_id, envelope: envelope}
    end

    test "the command previews the exact backlog and totals all batches on execution" do
      alias Mix.Tasks.Ixway.ServedBackfill, as: BackfillTask
      import ExUnit.CaptureIO

      oban = Application.fetch_env!(:ixway, Oban)
      on_exit(fn -> Application.put_env(:ixway, Oban, oban) end)
      first = legacy_row!([], true)
      second = legacy_row!([response_body: "{}"], true)
      absent = legacy_row!([], false)
      assert_raise Mix.Error, ~r/batch size/, fn -> BackfillTask.run(~w(--batch 1001)) end
      assert %{"pending" => 2} = capture_io(fn -> BackfillTask.run([]) end) |> Jason.decode!()
      assert row(first.chain_id).served_source == nil

      output = capture_io(fn -> BackfillTask.run(~w(--execute --batch 1)) end)
      assert [_, totals] = String.split(output, "\n", trim: true)
      assert %{"scanned" => 2, "written" => 1, "no_model" => 1} = Jason.decode!(totals)
      assert row(first.chain_id).served_source == "capture"
      assert row(second.chain_id).served_source == nil
      assert row(absent.chain_id).served_source == nil
    end

    defp backfill_all do
      Stream.unfold(nil, fn
        :done ->
          nil

        cursor ->
          summary = ServedBackfill.run(limit: 50, after: cursor)
          {summary, summary.cursor || :done}
      end)
      |> Enum.reduce(%{written: 0, no_model: 0}, fn s, acc ->
        %{written: acc.written + s.written, no_model: acc.no_model + s.no_model}
      end)
    end

    test "writes what settlement would have read from the same bytes, and the chain still verifies" do
      %{chain_id: chain_id, envelope: envelope} = legacy_row!([], true)

      settled = Settlement.prepare(envelope).fields
      assert settled.served_source == "response"

      assert backfill_all().written >= 1

      assert %{
               served_model: model,
               served_source: "capture",
               served_config_fingerprint: fingerprint,
               served_service_tier: tier,
               served_response_id: id,
               hash_version: 4
             } = row(chain_id)

      assert {model, fingerprint, tier, id} ==
               {settled.served_model, settled.served_config_fingerprint,
                settled.served_service_tier, settled.served_response_id}

      assert model == "NitrAI/VibeThinker-3B:latest"
      assert %{ok?: true, rows: 1} = Chain.verify(chain_id: chain_id)
    end

    test "fills the provider's conversation id with the served fields" do
      %{chain_id: chain_id} =
        legacy_row!(
          [
            ingress_dialect: :responses,
            path: "/v1/responses",
            stream: false,
            response_body: responses_with_conversation("conv_backfill")
          ],
          true
        )

      assert backfill_all().written >= 1

      assert %{
               served_source: "capture",
               provider_conversation_id: "conv_backfill",
               hash_version: 4
             } = row(chain_id)

      assert %{ok?: true, rows: 1} = Chain.verify(chain_id: chain_id)
    end

    test "parity holds for every dialect's reader" do
      bodies = [
        {:anthropic, false, "openai_compatible/ollama_message.json"},
        {:anthropic, true, "anthropic_wire/ollama_text_stream.sse"},
        {:responses, false, "openai_compatible/ollama_responses.json"},
        {:responses, false, :conversation},
        {:openai_chat, true, "openai_compatible/ollama_chat_stream.sse"}
      ]

      for {dialect, stream, path} <- bodies do
        body =
          case path do
            :conversation -> responses_with_conversation("conv_parity")
            path -> File.read!(Path.join(@fixtures, path))
          end

        settled =
          Settlement.prepare(
            envelope("parity", ingress_dialect: dialect, stream: stream, response_body: body)
          ).fields

        assert Map.take(settled, [
                 :served_source,
                 :served_model,
                 :served_config_fingerprint,
                 :served_service_tier,
                 :served_response_id,
                 :provider_conversation_id,
                 :served_item_ids
               ]) ==
                 ServedBackfill.read(body, dialect, stream: stream, http_status: 200),
               inspect(path)

        assert settled.served_model != nil
        assert settled.provider_conversation_id == if(path == :conversation, do: "conv_parity")
      end
    end

    test "never touches a v5 row, a translated row, a cache hit or a row without a capture" do
      v5 = "served-v5-#{System.unique_integer([:positive])}"
      Observe.emit(envelope(v5, []))
      Observe.sync()
      # Even a v5 row with no source and a retained capture is not eligible:
      # its hash covers the served fields.
      %{rows: [[v5_id]]} =
        Repo.query!(
          "UPDATE gateway_requests SET served_source = NULL, served_model = NULL WHERE session_id = $1 RETURNING id",
          [v5]
        )

      Repo.insert_all("raw_captures", [
        %{
          id: Ecto.UUID.bingenerate(),
          gateway_request_id: v5_id,
          method: "POST",
          path: "/v1/chat/completions",
          request_body: "{}",
          response_body:
            File.read!(Path.join(@fixtures, "openai_compatible/ollama_chat_stream.sse")),
          chunk_timings: [],
          inserted_at: DateTime.utc_now()
        }
      ])

      translated = legacy_row!([egress_path: :req_llm, relay: nil], true)

      cached =
        legacy_row!(
          [
            routing_decision: %Ixway.Gateway.RoutingDecision{
              requested_model: "local-alias",
              attempts: [%{target: %{backend: "b", model: "m"}, outcome: :semantic_cache}]
            }
          ],
          true
        )

      uncaptured = legacy_row!([], false)

      backfill_all()

      assert %{served_source: nil, served_model: nil, hash_version: 5} = row(v5)

      for legacy <- [translated, cached, uncaptured] do
        assert %{served_source: nil, served_model: nil} = row(legacy.chain_id)
      end
    end
  end
end
