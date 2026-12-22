defmodule Ixway.Egress.BillingUsageTest do
  use ExUnit.Case, async: true
  alias Ixway.Dialect.Anthropic
  alias Ixway.Egress.BillingUsage
  alias Ixway.Egress.ReqLLM, as: Translation
  alias ReqLLM.Providers.AmazonBedrock.Converse

  defp normalized(raw) do
    wire = Translation.normalize_usage(raw)
    BillingUsage.settlement(raw, if(wire, do: Anthropic.normalize_usage(wire)))
  end

  test "merged usage flags preserve missing input and legitimate reported zero" do
    missing = ReqLLM.Usage.normalize(%{output_tokens: 12}) |> normalized()
    assert missing["input_tokens"] == nil
    refute missing["usage_complete"]
    zero = ReqLLM.Usage.normalize(%{input_tokens: 0, output_tokens: 0}) |> normalized()
    assert zero["usage_complete"]
    assert normalized(ReqLLM.Usage.normalize(%{})) == nil
  end

  test "an OpenAI-wire total above prompt + completion is thinking billed as output" do
    # Gemini's OpenAI layer, recorded 2026-11-29: 29 thought tokens appear
    # only in total_tokens. Stream events also carry the :output alias.
    raw = %{input_tokens: 7, output_tokens: 0, total_tokens: 36, reasoning_tokens: 0}

    for raw <- [raw, Map.merge(raw, %{input: 7, output: 0, reasoning: 0})] do
      prepared = BillingUsage.prepare(raw, :wire_shape)
      assert prepared.output_tokens == 29
      assert prepared.reasoning_tokens == 29
      refute prepared[:billing_usage_complete] == false
      assert normalized(prepared)["output_tokens"] == 29
    end
  end

  test "a total that adds up, or one explained by tool-use prompts or native reasoning, is kept" do
    exact =
      BillingUsage.prepare(%{input_tokens: 7, output_tokens: 3, total_tokens: 10}, :wire_shape)

    assert exact.output_tokens == 3

    for extra <- [
          %{tool_use_input_tokens: 5},
          %{add_reasoning_to_cost: true},
          %{input_includes_cached: false}
        ] do
      raw = Map.merge(%{input_tokens: 7, output_tokens: 3, total_tokens: 15}, extra)
      assert BillingUsage.prepare(raw, :wire_shape).output_tokens == 3
    end
  end

  test "Anthropic input is not reduced twice and cache duration evidence survives translation" do
    raw =
      ReqLLM.Usage.normalize(%{
        input_tokens: 10,
        output_tokens: 5,
        cache_read_input_tokens: 50,
        cache_creation_input_tokens: 30,
        cache_creation: %{ephemeral_5m_input_tokens: 10, ephemeral_1h_input_tokens: 20}
      })

    u = normalized(raw)
    assert u["input_tokens"] == 10
    assert u["cache_read_tokens"] == 50
    assert u["cache_write_5m_tokens"] == 10
    assert u["cache_write_1h_tokens"] == 20
    assert u["cache_write_tokens"] == nil
    assert u["usage_complete"]
    refute normalized(%{raw | cache_write_tokens_by_ttl: %{"1h" => 20}})["usage_complete"]
  end

  test "decoded zeroes without reliable wire presence cannot prove complete usage" do
    for raw <- [%{input_tokens: 0, output_tokens: 0}, %{input_tokens: 0, output_tokens: 5}] do
      u = raw |> BillingUsage.prepare(:wire_shape) |> normalized()
      assert is_nil(u) or u["usage_complete"] == false
    end
  end

  test "billing-only reasoning and non-token meters survive translation" do
    u =
      ReqLLM.Usage.normalize(%{
        input_tokens: 20,
        output_tokens: 5,
        reasoning_tokens: 10,
        add_reasoning_to_cost: true,
        tool_usage: %{web_search: %{count: 2, unit: "call"}},
        cache_storage_token_hours: 250
      })
      |> normalized()

    assert u["output_tokens"] == 5
    assert u["reasoning_tokens"] == 10
    assert u["add_reasoning_to_cost"]
    assert u["cache_storage_token_hours"] == 250
    assert u["tool_usage"] != %{}
  end

  test "OpenAI-inclusive input and generic cache writes remain disjoint" do
    u =
      ReqLLM.Usage.normalize(%{
        input_tokens: 100,
        output_tokens: 2,
        cached_tokens: 60,
        cache_write_tokens: 20
      })
      |> normalized()

    assert u["input_tokens"] == 20
    assert u["cache_write_tokens"] == 20
    assert u["cache_write_5m_tokens"] == nil
    assert u["cache_write_1h_tokens"] == nil
  end

  test "Converse unary and stream decoders settle the same uncached input, reads and duration-specific writes" do
    aws = %{
      "inputTokens" => 11,
      "outputTokens" => 7,
      "totalTokens" => 26,
      "cacheReadInputTokens" => 5,
      "cacheWriteInputTokens" => 3,
      "cacheDetails" => [
        %{"ttl" => "1h", "inputTokens" => 1},
        %{"ttl" => "5m", "inputTokens" => 2}
      ]
    }

    body = %{
      "output" => %{"message" => %{"role" => "assistant", "content" => [%{"text" => "OK"}]}},
      "stopReason" => "end_turn",
      "usage" => aws
    }

    assert {:ok, response} = Converse.parse_response(body, [])
    unary = BillingUsage.prepare(response.usage, :bedrock_converse, response.provider_meta)
    assert {:ok, chunk} = Converse.parse_stream_chunk(%{"metadata" => %{"usage" => aws}}, "model")

    events = projected_events([ReqLLM.StreamChunk.text("OK"), chunk])

    assert Enum.any?(
             events,
             &match?(%{type: :provider_event, data: %{ixway_closing_usage: true}}, &1)
           )

    assert [streamed] =
             for(%{type: :provider_event, data: %{ixway_bedrock_usage: raw}} <- events, do: raw)

    assert normalized(BillingUsage.prepare(streamed, :bedrock_converse)) == normalized(unary)

    assert %{
             "input_tokens" => 11,
             "output_tokens" => 7,
             "cache_read_tokens" => 5,
             "cache_write_tokens" => nil,
             "cache_write_1h_tokens" => 1,
             "cache_write_5m_tokens" => 2,
             "usage_complete" => true
           } = normalized(unary)

    for details <- [
          [%{"ttl" => "5m", "inputTokens" => 1}],
          [%{"ttl" => "2h", "inputTokens" => 3}]
        ] do
      partial = BillingUsage.prepare(response.usage, :bedrock_converse, %{cache_details: details})
      refute normalized(partial)["usage_complete"]
    end

    generic = BillingUsage.prepare(response.usage, :bedrock_converse)

    assert %{"cache_write_tokens" => 3, "cache_write_5m_tokens" => nil, "usage_complete" => true} =
             normalized(generic)
  end

  test "legacy Converse stream counts abstain on a combined cache tier" do
    legacy = %{input_tokens: 11, output_tokens: 7, cached_tokens: 8}
    chunk = ReqLLM.StreamChunk.meta(%{usage: legacy})
    assert [tracked, _] = BillingUsage.track_stream([chunk], :bedrock_converse) |> Enum.to_list()
    assert BillingUsage.prepare(tracked.metadata.ixway_bedrock_usage, :bedrock_converse) == nil

    # Before the canonical cache keys were added, the Converse decoder
    # exposed separate read and creation aliases with exclusive input.
    split =
      %{legacy | cached_tokens: 5}
      |> Map.merge(%{cache_creation_tokens: 3, input_includes_cached: false})

    assert %{"input_tokens" => 11, "cache_read_tokens" => 5, "cache_write_tokens" => 3} =
             split |> BillingUsage.prepare(:bedrock_converse) |> normalized()
  end

  defp projected_events(chunks) do
    {:ok, model} = ReqLLM.model(%{provider: :amazon_bedrock, id: "amazon.nova-lite-v1:0"})

    handle =
      start_supervised!({ReqLLM.StreamResponse.MetadataHandle, fn -> %{finish_reason: :stop} end})

    %ReqLLM.StreamResponse{
      stream: BillingUsage.track_stream(chunks, :bedrock_converse),
      metadata_handle: handle,
      context: ReqLLM.Context.new([]),
      model: model,
      cancel: fn -> :ok end
    }
    |> ReqLLM.StreamResponse.events()
    |> Enum.to_list()
  end
end
