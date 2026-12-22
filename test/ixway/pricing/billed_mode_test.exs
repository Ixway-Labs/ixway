defmodule Ixway.Pricing.BilledModeTest do
  use ExUnit.Case, async: true

  alias Ixway.Observe.Envelope
  alias Ixway.Pricing.BilledMode

  defp envelope(attrs \\ []) do
    struct!(
      %Envelope{
        ingress_dialect: :anthropic,
        method: "POST",
        path: "/v1/messages",
        requested_at: ~U[2026-10-30 00:00:00Z],
        egress_path: :passthrough,
        status: :ok,
        stream: true
      },
      attrs
    )
  end

  describe "the billed mode" do
    test "absent everywhere, it is the API's documented default" do
      mode = BilledMode.read(envelope(), %{}, %{}, nil)

      assert %{
               api: "interactive",
               inference_geo: "global",
               service_tier: "standard",
               speed: "standard"
             } = mode

      assert BilledMode.nonstandard_reason(mode) == nil
    end

    test "a returned fact beats a requested one; not_available asserts nothing" do
      returned =
        BilledMode.read(
          envelope(),
          %{"inference_geo" => "global"},
          %{"inference_geo" => "us"},
          nil
        )

      assert returned.inference_geo == "global"

      requested =
        BilledMode.read(
          envelope(),
          %{"inference_geo" => "not_available"},
          %{"inference_geo" => "us"},
          nil
        )

      assert requested.inference_geo == "us"
      assert BilledMode.nonstandard_reason(requested) == "inference_geo_us_unpriced"

      assert BilledMode.read(envelope(), %{"inference_geo" => "not_available"}, %{}, nil).inference_geo ==
               "global"
    end

    test "service tiers: standard and the APIs' defaults price, the rest refuse a total" do
      for tier <- ~w(standard default auto standard_only) do
        mode = BilledMode.read(envelope(), %{}, %{"service_tier" => tier}, nil)
        assert BilledMode.nonstandard_reason(mode) == nil, tier
      end

      for tier <- ~w(priority flex fast ultrafast scale) do
        mode =
          BilledMode.read(
            envelope(ingress_dialect: :openai_chat),
            %{},
            %{"service_tier" => tier},
            nil
          )

        assert BilledMode.nonstandard_reason(mode) == "service_tier_#{tier}_unpriced", tier
      end

      returned =
        BilledMode.read(
          envelope(),
          %{"service_tier" => "priority"},
          %{"service_tier" => "auto"},
          nil
        )

      assert BilledMode.nonstandard_reason(returned) == "service_tier_priority_unpriced"
    end

    test "the native batch path is the batch API, which is not a reason to refuse" do
      mode = BilledMode.read(envelope(egress_path: :native_batch), %{}, %{}, nil)
      assert mode.api == "batch"
      assert BilledMode.nonstandard_reason(mode) == nil
    end
  end

  describe "fees" do
    test "Anthropic's server_tool_use counts every reported tool" do
      usage = %{"server_tool_use" => %{"web_search_requests" => 3, "web_fetch_requests" => 1}}
      mode = BilledMode.read(envelope(), usage, %{}, nil)
      assert mode.fees == %{"web_search" => 3, "web_fetch" => 1}
      assert mode.unmetered == []
    end

    test "a translated unary response counted every tool it used" do
      request = %{"tools" => [%{"type" => "web_search_20250305", "name" => "web_search"}]}
      translated = envelope(egress_path: :req_llm, stream: false)

      counted =
        BilledMode.read(
          translated,
          %{"tool_usage" => %{web_search: %{count: 2, unit: :call}}},
          request,
          nil
        )

      assert counted.fees == %{"web_search" => 2}

      none = BilledMode.read(translated, %{"tool_usage" => %{}}, request, nil)
      assert none.fees == %{"web_search" => 0}
      assert none.unmetered == []
    end

    test "a translated stream's missing count proves nothing" do
      request = %{"tools" => [%{"type" => "web_search_20250305", "name" => "web_search"}]}

      mode =
        BilledMode.read(
          envelope(egress_path: :req_llm, stream: true),
          %{"tool_usage" => %{}},
          request,
          nil
        )

      assert mode.unmetered == ["web_search"]
    end

    test "Responses tools are read from the top level and from Codex's nested carriage" do
      request = %{
        "model" => "gpt-5",
        "tools" => [
          %{"type" => "web_search_preview_2025_03_11"},
          %{"type" => "function", "name" => "f"}
        ],
        "input" => [
          %{
            "type" => "additional_tools",
            "tools" => [%{"tools" => [%{"type" => "file_search"}]}]
          }
        ]
      }

      mode = BilledMode.read(envelope(ingress_dialect: :responses), %{}, request, nil)
      assert mode.unmetered == ["file_search", "web_search_preview"]
    end

    test "Chat web_search_options is never metered" do
      request = %{"web_search_options" => %{}}
      mode = BilledMode.read(envelope(ingress_dialect: :openai_chat), %{}, request, nil)
      assert mode.unmetered == ["web_search"]
    end

    test "Chat declares OpenRouter's web search by its server tool or its deprecated plugin" do
      chat = envelope(ingress_dialect: :openai_chat)
      function = %{"type" => "function", "function" => %{"name" => "f"}}
      tool = %{"type" => "openrouter:web_search", "parameters" => %{"max_results" => 3}}

      assert BilledMode.read(chat, %{}, %{"tools" => [tool, function]}, nil).unmetered == [
               "web_search"
             ]

      assert BilledMode.read(chat, %{}, %{"plugins" => [%{"id" => "web"}]}, nil).unmetered == [
               "web_search"
             ]

      assert BilledMode.read(chat, %{}, %{"tools" => [function]}, nil).unmetered == []

      assert BilledMode.read(chat, %{}, %{"plugins" => [%{"id" => "file-parser"}]}, nil).unmetered ==
               []
    end

    test "only a finished Anthropic response proves a declared search never ran" do
      request = %{"tools" => [%{"type" => "web_search_20250305", "name" => "web_search"}]}
      finished = [%{json: %{"type" => "message_start"}}, %{json: %{"type" => "message_stop"}}]

      assert BilledMode.read(envelope(), %{}, request, finished).fees == %{"web_search" => 0}

      assert BilledMode.read(envelope(), %{}, request, Enum.take(finished, 1)).unmetered == [
               "web_search"
             ]

      assert BilledMode.read(envelope(interrupted: true), %{}, request, finished).unmetered ==
               ["web_search"]

      unary = envelope(stream: false, response_body: ~s({"content":[],"stop_reason":"end_turn"}))
      assert BilledMode.read(unary, %{}, request, nil).fees == %{"web_search" => 0}
    end

    test "priced usage carries the search count only for a priced fee" do
      mode = %{fees: %{"web_search" => 2}}
      usage = %{"input_tokens" => 1}

      assert BilledMode.priced_usage(usage, mode, ["web_search"])["web_search_requests"] == 2
      assert BilledMode.priced_usage(usage, mode, []) == usage
    end
  end

  test "a partial row's budget amount is its floor; an unpriced one adds nothing" do
    assert Decimal.eq?(BilledMode.budget_usd(%{cost_usd: Decimal.new("0.5")}), Decimal.new("0.5"))

    assert Decimal.eq?(
             BilledMode.budget_usd(%{
               cost_usd: nil,
               basis: "catalog_partial",
               breakdown: %{"priced_usd" => "0.007"}
             }),
             Decimal.new("0.007")
           )

    assert BilledMode.budget_usd(%{
             cost_usd: nil,
             cost_basis: "catalog_mode_unpriced",
             cost_breakdown: %{"priced_usd" => "0.007"}
           }) == nil
  end
end
