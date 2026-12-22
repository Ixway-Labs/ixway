defmodule Ixway.Pricing.CompactionTest do
  use Ixway.DataCase, async: false

  alias Ixway.Dialect.Anthropic
  alias Ixway.Economics.{Tariff, Tariffs}
  alias Ixway.Gateway.RoutingDecision
  alias Ixway.Observe.{Envelope, Settlement}
  alias Ixway.Pricing
  alias Ixway.Pricing.{PriceRow, Table}

  @model "compaction-pricing-fixture"
  @at ~U[2026-11-15 00:00:00Z]

  setup do
    for {meter, rate} <- [
          {"input", "3"},
          {"output", "15"},
          {"cache_read", "0.3"},
          {"cache_write_5m", "3.75"},
          {"cache_write_1h", "6"}
        ] do
      Repo.insert!(%PriceRow{
        pattern: @model,
        usage_type: meter,
        usd_per_million: Decimal.new(rate),
        effective_from: ~U[2026-01-01 00:00:00Z],
        provenance: "catalog"
      })
    end

    Table.refresh()
    on_exit(fn -> Table.refresh() end)
    :ok
  end

  test "streamed and unary settlement price every iteration once with cache lifetime provenance" do
    raw = usage()

    for stream <- [false, true] do
      settled = settle(raw, stream)
      # Main message stays 23k/1k; billed cost also includes 180k/3.5k compaction,
      # 10k cache reads, 2k 5m writes and 1k 1h writes.
      assert settled.usage["input_tokens"] == 23_000
      assert settled.usage["output_tokens"] == 1000
      assert settled.usage_json == raw
      assert Decimal.equal?(settled.costing.cost_usd, "0.693")
      refute settled.fields.unpriced
      assert Decimal.equal?(settled.fields.cost_usd, "0.693")

      assert Enum.any?(
               settled.fields.cost_line_items,
               &(&1["iteration_type"] == "compaction" and &1["iteration_index"] == 0)
             )

      assert Enum.any?(
               settled.fields.cost_line_items,
               &(&1["usage_type"] == "cache_write_1h" and &1["tokens"] == 1000)
             )
    end
  end

  test "compaction disabled and message-only beta usage cost the same without double counting" do
    raw = Map.delete(usage(), "iterations")
    plain = settle(raw, false)
    beta = settle(Map.put(raw, "iterations", [Map.put(raw, "type", "message")]), false)
    assert Decimal.equal?(plain.fields.cost_usd, "0.084")
    assert Decimal.equal?(beta.fields.cost_usd, plain.fields.cost_usd)
    assert Enum.all?(beta.fields.cost_line_items, &(&1["iteration_type"] == "message"))
  end

  @tag :regression
  test "streamed and unary custom-tariff settlement cannot store message-only totals" do
    {:ok, tariff} =
      Tariff.normalize(%{
        "currency" => "USD",
        "source" => "compaction-legacy-tariff-fixture",
        "coverage" => "request",
        "effective_from" => "2026-01-01T00:00:00Z",
        "components" =>
          for {meter, rate} <- [{"input", "3"}, {"output", "15"}] do
            %{
              "id" => meter,
              "meter" => meter,
              "rate" => rate,
              "per" => 1_000_000,
              "when" => %{},
              "charge_scope" => "full_request"
            }
          end
      })

    key = Tariffs.key(%{backend: "compaction-custom", model: @model})

    decision = %RoutingDecision{
      feature_values: %{
        economics: %{"tariffs" => %{key => tariff}, "terms" => %{"request_coverage" => true}}
      }
    }

    for raw <- [usage(), Map.put(usage(), "iterations", nil)], stream <- [false, true] do
      result = settle(raw, stream, decision)
      assert result.fields.cost_basis == "conditional_tariff"
      assert result.fields.unpriced
      assert result.fields.cost_usd == nil
      assert result.usage_json == raw
    end

    ordinary = settle(Map.delete(usage(), "iterations"), false, decision)
    refute ordinary.fields.unpriced
    assert Decimal.equal?(ordinary.fields.cost_usd, "0.084")
  end

  test "multiple compactions retain all sampling charges and missing rates leave the total unknown" do
    raw = usage()
    [compaction, message] = raw["iterations"]

    raw =
      raw
      |> Map.put("iterations", [compaction, message, compaction, message])
      |> Map.put("input_tokens", 46_000)
      |> Map.put("output_tokens", 2000)

    assert Decimal.equal?(settle(raw, false).fields.cost_usd, "1.386")

    Repo.delete_all(
      from(p in PriceRow, where: p.pattern == @model and p.usage_type == "cache_read")
    )

    Table.refresh()
    assert %{unpriced: true, cost_usd: nil} = settle(raw, false).fields
  end

  test "malformed iteration evidence preserves top-level lines but never supplies a total" do
    bad = [
      nil,
      [],
      %{},
      [nil],
      [%{"type" => "future", "input_tokens" => 1, "output_tokens" => 1}],
      [%{"type" => "compaction", "input_tokens" => -1, "output_tokens" => 1}],
      [%{"type" => "message", "input_tokens" => 1}],
      [
        %{
          "type" => "message",
          "input_tokens" => 1,
          "output_tokens" => 1,
          "cache_creation_input_tokens" => 5,
          "cache_creation" => %{
            "ephemeral_5m_input_tokens" => 2,
            "ephemeral_1h_input_tokens" => 2
          }
        }
      ]
    ]

    for invalid <- bad, stream <- [false, true] do
      result = settle(Map.put(usage(), "iterations", invalid), stream)
      assert result.fields.unpriced
      assert result.fields.cost_usd == nil
      assert result.fields.cost_line_items != nil
      assert result.usage_json["iterations"] == invalid
    end
  end

  test "malformed nested iteration detail cannot crash observation or supply a total" do
    raw = usage()
    [compaction, message] = raw["iterations"]

    for details <- ["invalid", [], %{"thinking_tokens" => -1}] do
      invalid = Map.put(compaction, "output_tokens_details", details)

      assert %{unpriced: true, cost_usd: nil} =
               settle(Map.put(raw, "iterations", [invalid, message]), false).fields
    end
  end

  test "an interrupted stream has no total even with reported sampling usage" do
    {normalized, _} = Anthropic.extract_usage(false, 200, Jason.encode!(%{usage: usage()}))
    cost = Pricing.cost(@model, Map.put(normalized, "usage_complete", false), @at)
    assert cost.unpriced
    assert cost.cost_usd == nil
    assert Enum.any?(cost.line_items, &(&1.iteration_type == "compaction"))

    reference =
      Pricing.reference_cost(
        normalized,
        %{"input" => Decimal.new(3), "output" => Decimal.new(15)},
        "test"
      )

    # cache meters have no reference rates
    assert reference.unpriced
  end

  test "request-level search fees are priced once outside the sampling loop" do
    Repo.insert!(%PriceRow{
      pattern: @model,
      usage_type: "web_search",
      usd_per_million: Decimal.new(10_000),
      effective_from: ~U[2026-01-01 00:00:00Z],
      provenance: "catalog"
    })

    Table.refresh()
    raw = Map.put(usage(), "server_tool_use", %{"web_search_requests" => 2})
    result = settle(raw, false)
    assert Decimal.equal?(result.fields.cost_usd, "0.713")
    assert [fee] = Enum.filter(result.fields.cost_line_items, &(&1["usage_type"] == "web_search"))
    assert fee["tokens"] == 2
    refute Map.has_key?(fee, "iteration_index")
  end

  test "iteration totals that contradict reported message usage remain unknown" do
    raw = Map.put(usage(), "input_tokens", 1)
    assert %{unpriced: true, cost_usd: nil} = settle(raw, false).fields
  end

  test "reported cache charges cannot disappear from the iteration breakdown" do
    for extra <- [
          %{"cache_read_input_tokens" => 10_001},
          %{"cache_creation_input_tokens" => 3001},
          %{
            "cache_creation" => %{
              "ephemeral_5m_input_tokens" => 0,
              "ephemeral_1h_input_tokens" => 1001
            }
          }
        ],
        stream <- [false, true] do
      raw = Map.merge(usage(), extra)
      result = settle(raw, stream)
      assert result.fields.unpriced
      assert result.fields.cost_usd == nil
      assert result.usage_json == raw
    end

    # Top-level cache counts need not include compaction; do not add them again.
    raw =
      Map.merge(usage(), %{
        "cache_read_input_tokens" => 100,
        "cache_creation_input_tokens" => 3000,
        "cache_creation" => nil
      })

    assert Decimal.equal?(settle(raw, false).fields.cost_usd, "0.693")
  end

  test "malformed top-level nested usage cannot lose observation or price a partial request" do
    for key <- ~w(cache_creation output_tokens_details),
        value <- [[], "invalid", false],
        iterations <- [true, false],
        stream <- [false, true] do
      raw = Map.put(usage(), key, value)
      raw = if iterations, do: raw, else: Map.delete(raw, "iterations")
      result = settle(raw, stream)
      assert result.fields.unpriced
      assert result.fields.cost_usd == nil
      assert result.usage_json == raw
    end
  end

  test "nullable provider detail objects preserve authoritative token billing" do
    iteration = fn type, input, output ->
      %{
        "type" => type,
        "input_tokens" => input,
        "output_tokens" => output,
        "cache_creation" => nil,
        "cache_creation_input_tokens" => 0,
        "cache_read_input_tokens" => 0,
        "output_tokens_details" => nil
      }
    end

    raw = %{
      "input_tokens" => 23_000,
      "output_tokens" => 1000,
      "cache_creation" => nil,
      "cache_creation_input_tokens" => nil,
      "cache_read_input_tokens" => nil,
      "output_tokens_details" => nil,
      "iterations" => [
        iteration.("compaction", 180_000, 3500),
        iteration.("message", 23_000, 1000)
      ]
    }

    for stream <- [false, true] do
      result = settle(raw, stream)
      refute result.fields.unpriced
      assert Decimal.equal?(result.fields.cost_usd, "0.6765")
      assert result.usage_json == raw

      assert Decimal.equal?(
               settle(Map.delete(raw, "iterations"), stream).fields.cost_usd,
               "0.084"
             )
    end
  end

  # The 2.1.332 corpus streams no `iterations` array (the 2.1.220 recording
  # did), so the observed message-iteration shape is a small synthetic stream
  # copied from that recording's `message_delta`. The compaction-iteration
  # shape has its own real capture in `live_compaction_fixture_test.exs`.
  test "a provider stream retains the observed message iteration shape" do
    start = %{
      "type" => "message_start",
      "message" => %{"usage" => %{"input_tokens" => 2, "output_tokens" => 3}}
    }

    delta = %{
      "type" => "message_delta",
      "delta" => %{"stop_reason" => "tool_use"},
      "usage" => %{
        "input_tokens" => 2,
        "output_tokens" => 666,
        "cache_creation_input_tokens" => 114_007,
        "cache_read_input_tokens" => 0,
        "iterations" => [
          %{
            "type" => "message",
            "input_tokens" => 2,
            "output_tokens" => 666,
            "cache_creation_input_tokens" => 114_007,
            "cache_read_input_tokens" => 0,
            "cache_creation" => %{
              "ephemeral_1h_input_tokens" => 114_007,
              "ephemeral_5m_input_tokens" => 0
            }
          }
        ]
      }
    }

    response =
      "event: message_start\ndata: #{Jason.encode!(start)}\n\n" <>
        "event: message_delta\ndata: #{Jason.encode!(delta)}\n\n"

    {normalized, raw} = Anthropic.extract_usage(true, 200, response)
    assert [%{"type" => "message", "cache_creation" => _}] = raw["iterations"]

    assert [%{"iteration_type" => "message", "input_tokens" => 2}] =
             normalized["billing_iterations"]
  end

  defp usage do
    %{
      "input_tokens" => 23_000,
      "output_tokens" => 1000,
      "iterations" => [
        %{
          "type" => "compaction",
          "input_tokens" => 180_000,
          "output_tokens" => 3500,
          "cache_read_input_tokens" => 10_000,
          "cache_creation_input_tokens" => 3000,
          "cache_creation" => %{
            "ephemeral_5m_input_tokens" => 2000,
            "ephemeral_1h_input_tokens" => 1000
          }
        },
        %{"type" => "message", "input_tokens" => 23_000, "output_tokens" => 1000}
      ]
    }
  end

  defp settle(raw, stream, decision \\ nil) do
    body =
      if stream do
        start = %{
          "type" => "message_start",
          "message" => %{
            "usage" => %{"input_tokens" => raw["input_tokens"], "output_tokens" => 1}
          }
        }

        stop = %{
          "type" => "message_delta",
          "delta" => %{"stop_reason" => "end_turn"},
          "usage" => raw
        }

        Enum.map_join([start, stop], "", &("data: " <> Jason.encode!(&1) <> "\n\n"))
      else
        Jason.encode!(%{"usage" => raw})
      end

    Settlement.prepare(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: @at,
      status: :ok,
      http_status: 200,
      stream: stream,
      requested_model: @model,
      resolved_model: @model,
      backend_id: if(decision, do: "compaction-custom"),
      routing_decision: decision,
      request_body: Jason.encode!(%{model: @model, messages: []}),
      response_body: body
    })
  end
end
