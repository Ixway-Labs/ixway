defmodule Ixway.Economics.SharedPricingTest do
  use ExUnit.Case, async: true
  alias Ixway.Dialect.Anthropic
  alias Ixway.Economics.{Catalog, SharedPricing, Tariff}
  alias Ixway.Egress.BillingUsage
  alias Ixway.Egress.ReqLLM, as: Translation
  alias Mix.Dep.Lock
  alias ReqLLM.Providers.Anthropic.Response, as: AnthropicResponse

  defp document(provider, model, context) do
    {:ok, model} = LLMDB.model(provider, model)

    {:ok, proposal} =
      Catalog.propose(model, %{
        "source" => "reviewed-test-catalog",
        "effective_from" => "2026-09-25T00:00:00Z",
        "coverage" => "request"
      })

    assert proposal["evaluator"] == "req_llm"
    {:ok, tariff} = Tariff.normalize(Map.put(proposal, "pricing_context", context))
    tariff
  end

  defp usage(input, output, extra \\ %{}),
    do:
      Map.merge(
        %{
          "input_tokens" => input,
          "output_tokens" => output,
          "input_includes_cached" => true,
          "usage_complete" => true
        },
        extra
      )

  test "pricing versions identify the actual locked and running evaluators" do
    locked = Lock.read()
    req_identity = locked_identity(:req_llm, locked[:req_llm])
    db_identity = locked_identity(:llm_db, locked[:llm_db])
    assert SharedPricing.version() == "req_llm-#{req_identity}/llmdb-#{db_identity}"
    assert String.ends_with?(Tariff.version(), "/" <> SharedPricing.version())
  end

  defp locked_identity(app, lock) do
    version = to_string(Application.spec(app, :vsn))

    case lock do
      {:hex, ^app, ^version, _, _, _, _, _} -> version
      {:git, _, revision, _} -> "#{version}+git.#{revision}"
    end
  end

  test "cache-inclusive whole-request boundaries use the merged calculator" do
    tariff =
      document(:openai, "gpt-6-sol", %{
        "api" => "responses",
        "service_tier" => "default",
        "regional_processing" => false
      })

    extras = %{"cache_read_tokens" => 20_000, "cache_write_tokens" => 10_000}
    short = Tariff.cost(tariff, usage(272_000, 100_000, extras), %{})
    long = Tariff.cost(tariff, usage(272_001, 100_000, extras), %{})
    assert Decimal.equal?(short.cost_usd, "1.513")
    assert Decimal.equal?(long.cost_usd, "2.526004")

    assert Enum.find(long.line_items, &(&1.component_id == "token.input.long_context")).tokens ==
             242_001

    assert long.breakdown["pricing_version"] == Tariff.version()
    assert long.breakdown["rounding"] == "component_usd_6_decimal_places"
    assert {:error, :bound_unavailable} = Tariff.upper_bound(tariff, 100_000, %{})
  end

  test "mixed TTLs retain separate quantities and derived rates" do
    tariff =
      document(:anthropic, "claude-fable-5-1", %{"api" => "chat", "inference_geo" => "global"})

    u =
      usage(1_000_000, 0, %{
        "input_includes_cached" => false,
        "cache_write_5m_tokens" => 4_000,
        "cache_write_1h_tokens" => 6_000
      })

    result = Tariff.cost(tariff, u, %{})
    assert Decimal.equal?(result.cost_usd, "10.17")

    assert Enum.find(result.line_items, &(&1.component_id == "token.cache_write.1h")).tokens ==
             6_000

    assert Enum.find(result.line_items, &(&1.usage_type == "cache_write_5m")).tokens == 4_000
    assert Enum.find(result.line_items, &(&1.usage_type == "cache_write_1h")).tokens == 6_000
    assert Tariff.cost(tariff, Map.put(u, "cache_write_tokens", 1), %{}).unpriced
  end

  test "sampling iterations cannot silently use only message usage in a conditional tariff" do
    tariff =
      document(:anthropic, "claude-fable-5-1", %{"api" => "chat", "inference_geo" => "global"})

    normalized =
      Anthropic.normalize_usage(%{
        "input_tokens" => 100,
        "output_tokens" => 10,
        "iterations" => [
          %{"type" => "compaction", "input_tokens" => 1000, "output_tokens" => 100},
          %{"type" => "message", "input_tokens" => 100, "output_tokens" => 10}
        ]
      })

    result = Tariff.cost(tariff, normalized, %{})
    assert result.unpriced
    assert result.cost_usd == nil
    assert result.breakdown["reason"] == "sampling_iteration_tariff_unqualified"
  end

  test "native ReqLLM decoding retains mixed TTLs through translated settlement" do
    {:ok, model} = LLMDB.model(:anthropic, "claude-fable-5-1")

    body = %{
      "id" => "msg_pricing",
      "model" => model.id,
      "type" => "message",
      "role" => "assistant",
      "content" => [%{"type" => "text", "text" => "ok"}],
      "stop_reason" => "end_turn",
      "usage" => %{
        "input_tokens" => 1_000_000,
        "output_tokens" => 100,
        "cache_creation_input_tokens" => 10_000,
        "cache_creation" => %{
          "ephemeral_5m_input_tokens" => 4_000,
          "ephemeral_1h_input_tokens" => 6_000
        }
      }
    }

    {:ok, response} = AnthropicResponse.decode_response(body, model)
    raw = BillingUsage.prepare(response.usage, :wire_shape)

    normalized =
      raw |> Translation.normalize_usage() |> Anthropic.normalize_usage()

    usage = BillingUsage.settlement(raw, normalized)
    tariff = document(:anthropic, model.id, %{"api" => "chat", "inference_geo" => "global"})
    assert Decimal.equal?(Tariff.cost(tariff, usage, %{}).cost_usd, "10.175")
  end

  test "derived rates and modifiers apply once and missing billing facts stay unknown" do
    tariff =
      document(:anthropic, "claude-fable-5-1", %{"api" => "batch", "inference_geo" => "us"})

    result =
      Tariff.cost(
        tariff,
        usage(1_000_000, 1_000_000, %{
          "input_includes_cached" => false,
          "cache_write_1h_tokens" => 10_000
        }),
        %{}
      )

    write = Enum.find(result.line_items, &(&1.component_id == "token.cache_write.1h"))
    assert Decimal.equal?(write.usd, "0.11")
    assert Decimal.equal?(write.usd_per_million, 11)
    assert Tariff.cost(tariff, usage(10, 10), %{"api" => "interactive"}).unpriced
    assert Tariff.cost(%{tariff | "pricing_context" => %{}}, usage(10, 10), %{}).unpriced
  end

  test "time-dependent USD rates require a confirmed period and retain their snapshot" do
    tariff = document(:deepseek, "deepseek-v4-flash", %{})
    assert Tariff.cost(tariff, usage(1_000_000, 1_000_000), %{}).unpriced
    peak = %{tariff | "pricing_context" => %{"pricing_period" => "peak"}}
    off_peak = %{tariff | "pricing_context" => %{"pricing_period" => "off_peak"}}
    assert Decimal.equal?(Tariff.cost(peak, usage(1_000_000, 1_000_000), %{}).cost_usd, "1.5")

    assert Decimal.equal?(
             Tariff.cost(off_peak, usage(1_000_000, 1_000_000), %{}).cost_usd,
             "0.75"
           )
  end

  test "incomplete usage, unknown coverage and non-USD documents cannot expose a dollar total" do
    tariff =
      document(:openai, "gpt-6-sol", %{
        "api" => "responses",
        "service_tier" => "default",
        "regional_processing" => false
      })

    for u <- [
          nil,
          usage(10, nil),
          usage(10, 10, %{"usage_complete" => false}),
          usage(10, 10, %{"billing_usage_complete" => false})
        ] do
      assert %{unpriced: true, cost_usd: nil} = Tariff.cost(tariff, u, %{})
    end

    assert %{unpriced: true, cost_usd: nil} =
             Tariff.cost(tariff, usage(10, 10), %{"request_coverage" => false})

    assert {:error, _} =
             tariff
             |> Map.delete("revision")
             |> Map.put("currency", "credits")
             |> Tariff.normalize()
  end
end
