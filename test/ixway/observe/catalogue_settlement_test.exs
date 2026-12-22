defmodule Ixway.Observe.CatalogueSettlementTest do
  # ADR-0277 decisions 2 to 6, settled end to end: catalogue rows loaded by
  # the seeder, a request's billed mode read from what settlement already
  # holds, and the three outcomes — a total, a known nonstandard mode left
  # unpriced, and a floor when a priced fee went unmetered.
  use Ixway.DataCase, async: false

  alias Ixway.Economics.Tariff
  alias Ixway.Gateway.{Budget, Keys, Registry, RoutingDecision}
  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, Rollups, Settlement}
  alias Ixway.Pricing.{Seeder, Table}

  @search_tool %{"type" => "web_search_20250305", "name" => "web_search", "max_uses" => 3}

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "cs-anthropic",
          provider: :anthropic,
          dialect: :anthropic,
          base_url: "https://api.anthropic.com",
          auth: :client_passthrough,
          models: ["claude-sonnet-5-5"]
        },
        %{
          id: "cs-openai",
          provider: :openai,
          dialect: :openai_chat,
          base_url: "https://api.openai.com",
          auth: :none,
          models: ["gpt-4o"]
        }
      ],
      aliases: [],
      intents: [],
      baseline: nil
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _} = Seeder.run(now: ~U[2026-01-01 00:00:00Z])
    Table.refresh()
    :ok
  end

  describe "an Anthropic passthrough stream" do
    test "reported web searches price on the web_search meter and the total is complete" do
      fields = settle(anthropic_stream(%{"server_tool_use" => %{"web_search_requests" => 2}}))

      refute fields.unpriced
      assert fields.cost_basis == nil
      # 1,000 in × $2/M + 500 out × $10/M + 2 searches × $10/1,000.
      assert Decimal.eq?(fields.cost_usd, Decimal.new("0.027"))
      assert %{"usage_type" => "web_search", "tokens" => 2} = line(fields, "web_search")
      assert fields.cost_breakdown == %{"pricing_version" => Tariff.version()}
    end

    test "US-only inference keeps its token lines and settles unpriced with its reason" do
      fields =
        settle(
          anthropic_stream(%{
            "inference_geo" => "us",
            "server_tool_use" => %{"web_search_requests" => 2}
          })
        )

      assert fields.unpriced
      assert fields.cost_usd == nil
      assert fields.cost_basis == "catalog_mode_unpriced"
      assert fields.cost_breakdown["reason"] == "inference_geo_us_unpriced"
      assert line(fields, "input")
      assert line(fields, "output")
    end

    test "a returned fact beats the requested one" do
      fields =
        settle(anthropic_stream(%{"inference_geo" => "global"}, %{"inference_geo" => "us"}))

      refute fields.unpriced
    end

    test "no geo on either side, or one the provider calls not_available, is the API default" do
      for usage <- [%{}, %{"inference_geo" => "not_available", "service_tier" => "standard"}] do
        fields = settle(anthropic_stream(usage))
        refute fields.unpriced, inspect(usage)
        assert Decimal.eq?(fields.cost_usd, Decimal.new("0.007"))
      end
    end

    test "fast mode settles unpriced" do
      fields = settle(anthropic_stream(%{}, %{"speed" => "fast"}))
      assert fields.cost_basis == "catalog_mode_unpriced"
      assert fields.cost_breakdown["reason"] == "speed_fast_unpriced"
    end

    test "a declared search the response never ran is a complete zero" do
      fields = settle(anthropic_stream(%{}, %{"tools" => [@search_tool]}))
      refute fields.unpriced
      assert Decimal.eq?(fields.cost_usd, Decimal.new("0.007"))
    end

    test "a search the response ran but usage never counted is a floor, not a total" do
      fields =
        settle(anthropic_stream(%{}, %{"tools" => [@search_tool]}, [search_block_event()]))

      assert fields.unpriced
      assert fields.cost_usd == nil
      assert fields.cost_basis == "catalog_partial"

      assert %{
               "coverage" => "partial",
               "priced_usd" => "0.007",
               "unmetered" => ["web_search"],
               "reason" => "fee_unmetered",
               "pricing_version" => version
             } = fields.cost_breakdown

      assert version == Tariff.version()
      assert line(fields, "input")
    end

    test "a counted search with no rate in force is a floor" do
      Repo.update_all(
        from(r in Ixway.Pricing.PriceRow, where: r.usage_type == "web_search"),
        set: [effective_to: ~U[2026-01-02 00:00:00Z]]
      )

      Table.refresh()

      fields = settle(anthropic_stream(%{"server_tool_use" => %{"web_search_requests" => 1}}))
      assert fields.cost_basis == "catalog_partial"
      assert fields.cost_breakdown["unmetered"] == ["web_search"]
      assert fields.cost_breakdown["priced_usd"] == "0.007"
    end

    test "a hosted tool the catalogue does not price is not a fee" do
      fetch = %{"type" => "web_fetch_20250910", "name" => "web_fetch"}
      fields = settle(anthropic_stream(%{}, %{"tools" => [fetch]}, [search_block_event()]))
      refute fields.unpriced
    end
  end

  test "OpenAI Chat web_search_options is unmetered, so the request records a floor" do
    fields = settle(chat_search_envelope())

    assert fields.cost_basis == "catalog_partial"
    assert fields.cost_usd == nil
    # 1,000 in × $2.50/M + 100 out × $10/M.
    assert fields.cost_breakdown["priced_usd"] == "0.0035"
    assert fields.cost_breakdown["unmetered"] == ["web_search"]

    sum =
      Enum.reduce(
        fields.cost_line_items,
        Decimal.new(0),
        &Decimal.add(&2, Decimal.new(&1["usd"]))
      )

    assert Decimal.eq?(sum, Decimal.new(fields.cost_breakdown["priced_usd"]))
  end

  test "a native batch keeps its own basis and multiplier" do
    envelope = %Envelope{
      anthropic_stream(%{"server_tool_use" => %{"web_search_requests" => 2}})
      | egress_path: :native_batch,
        routing_decision: %RoutingDecision{
          feature_values: %{native_batch: %{"price_multiplier" => 0.5}}
        }
    }

    fields = settle(envelope)
    assert fields.cost_basis == "native_batch_declared_multiplier"
    assert Decimal.eq?(fields.cost_usd, Decimal.new("0.0035"))
  end

  test "budgets record a partial row's floor, and nothing for a nonstandard mode" do
    {:ok, key, _token} =
      Keys.create_key(%{
        name: "cs-budget-#{System.unique_integer([:positive])}",
        budget_usd: Decimal.new(100),
        budget_window: "daily"
      })

    on_exit(fn -> Observe.sync() end)

    session = %{
      id: "cs-#{System.unique_integer([:positive])}",
      agent_id: nil,
      parent: nil,
      source: "client_header"
    }

    partial = %Envelope{chat_search_envelope() | key: key, session: session}
    Observe.emit(partial)

    us = %Envelope{
      anthropic_stream(%{"inference_geo" => "us"})
      | key: key,
        session: session
    }

    Observe.emit(us)
    Observe.sync()

    window = Budget.window_key("daily", partial.requested_at)
    assert Budget.spent_micro(key.id, window) == 3_500

    assert {:ok, 3_500} =
             Rollups.budget_spent_micro(key.id, Budget.window_key_string(window))
  end

  defp settle(envelope), do: Settlement.prepare(envelope).fields

  defp chat_search_envelope do
    %Envelope{
      base("cs-openai", "gpt-4o", :openai_chat)
      | request_body:
          Jason.encode!(%{
            "model" => "gpt-4o",
            "messages" => [%{"role" => "user", "content" => "news?"}],
            "web_search_options" => %{}
          }),
        egress_path: :req_llm,
        usage_override: %{
          "input_tokens" => 1000,
          "output_tokens" => 100,
          "input_includes_cached" => true,
          "usage_complete" => true
        }
    }
  end

  defp line(fields, usage_type),
    do: Enum.find(fields.cost_line_items || [], &(&1["usage_type"] == usage_type))

  defp base(backend, model, dialect) do
    at = DateTime.utc_now()

    %Envelope{
      ingress_dialect: dialect,
      method: "POST",
      path: "/v1/messages",
      requested_at: at,
      upstream_started_at: at,
      completed_at: DateTime.add(at, 1_000, :millisecond),
      status: :ok,
      http_status: 200,
      requested_model: model,
      resolved_model: model,
      backend_id: backend,
      egress_path: :passthrough,
      response_body: "{}"
    }
  end

  defp anthropic_stream(final_usage, request \\ %{}, content_events \\ []) do
    body =
      Map.merge(
        %{
          "model" => "claude-sonnet-5-5",
          "max_tokens" => 1024,
          "stream" => true,
          "messages" => [%{"role" => "user", "content" => "hello"}]
        },
        request
      )

    events =
      [
        %{
          "type" => "message_start",
          "message" => %{
            "id" => "msg_1",
            "type" => "message",
            "role" => "assistant",
            "model" => "claude-sonnet-5-5",
            "content" => [],
            "usage" => %{"input_tokens" => 1000, "output_tokens" => 1}
          }
        }
      ] ++
        content_events ++
        [
          %{
            "type" => "message_delta",
            "delta" => %{"stop_reason" => "end_turn"},
            "usage" => Map.merge(%{"output_tokens" => 500}, final_usage)
          },
          %{"type" => "message_stop"}
        ]

    sse =
      Enum.map_join(events, "", fn event ->
        "event: #{event["type"]}\ndata: #{Jason.encode!(event)}\n\n"
      end)

    %Envelope{
      base("cs-anthropic", "claude-sonnet-5-5", :anthropic)
      | request_body: Jason.encode!(body),
        response_body: sse,
        stream: true
    }
  end

  defp search_block_event do
    %{
      "type" => "content_block_start",
      "index" => 0,
      "content_block" => %{
        "type" => "server_tool_use",
        "id" => "srvtoolu_1",
        "name" => "web_search",
        "input" => %{}
      }
    }
  end
end
