defmodule IxwayWeb.CacheLiveTest do
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ecto.Adapters.SQL
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Observe.{CacheEconomics, RequestRecord}
  alias Ixway.Observe.SubscriptionValue
  alias Ixway.Pricing
  alias Ixway.Pricing.{CatalogRates, SubscriptionReference}
  alias Ixway.Query.Filter
  alias Ixway.Repo

  setup :register_and_log_in_user

  defp request!(attrs) do
    serial = System.unique_integer([:positive])
    at = DateTime.utc_now()

    %RequestRecord{
      status: attrs[:status] || "ok",
      interrupted: attrs[:interrupted] || false,
      requested_at: at,
      inserted_at: at,
      chain_id: "cache-economics-#{serial}",
      chain_seq: 1,
      idempotency_key: :crypto.strong_rand_bytes(32),
      row_hash: :crypto.strong_rand_bytes(32),
      unpriced: is_nil(attrs[:cost_usd]),
      backend_id: attrs[:backend_id],
      resolved_model: attrs[:model],
      application_name: attrs[:application],
      workflow_name: attrs[:workflow],
      workflow_version: attrs[:version],
      ingress_dialect: attrs[:dialect],
      cost_basis: attrs[:cost_basis],
      prompt_cache_outcome: attrs[:prompt_cache_outcome],
      egress_path: attrs[:egress_path],
      usage: attrs[:usage],
      input_includes_cached: attrs[:usage] && attrs[:usage]["input_includes_cached"],
      cost_usd: attrs[:cost_usd],
      cost_line_items: attrs[:cost_line_items]
    }
    |> Repo.insert!()
  end

  test "explicit write decisions are counted separately from provider cache observations", %{
    conn: conn
  } do
    request!(
      backend_id: "cache-openai",
      model: "gpt-6",
      dialect: "responses",
      prompt_cache_outcome: "explicit_marked",
      usage: %{"cache_write_tokens" => 1_024, "cache_read_tokens" => 0}
    )

    request!(
      backend_id: "cache-openai",
      model: "gpt-6",
      dialect: "responses",
      prompt_cache_outcome: "explicit_skipped",
      usage: %{"cache_write_tokens" => 0, "cache_read_tokens" => 0}
    )

    [row] = CacheEconomics.report(Filter.new(:requests))
    assert row.explicit_marked == 1
    assert row.explicit_skipped == 1
    assert row.write_tokens == 1_024

    {:ok, view, _html} = live(conn, ~p"/cache")
    render_async(view, 5_000)
    assert has_element?(view, "#cache-explicit-decisions", ~r/marked 1 OpenAI requests/)
    assert has_element?(view, "#cache-explicit-decisions", ~r/left\s+1 uncached/)
  end

  test "cache controls are read-only and link to Configure → Optimization", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/cache")

    refute has_element?(view, "#cache-controls form")

    assert has_element?(
             view,
             ~s(#cache-controls a#cache-configure-optimization[href^="/configure/optimization"]),
             "Configure"
           )
  end

  test "reads and writes are drawn as bars by backend, with the table behind the toggle", %{
    conn: conn
  } do
    request!(
      backend_id: "cache-bars",
      model: "claude-bars",
      dialect: "anthropic",
      usage: %{"cache_read_tokens" => 700, "cache_write_tokens" => 300}
    )

    {:ok, view, _html} = live(conn, ~p"/cache")
    render_async(view, 5_000)

    assert has_element?(view, "#cache-activity-viz-chart #cache-activity-chart")
    assert has_element?(view, "#cache-activity-chart", "cache-bars")
    assert has_element?(view, "#cache-activity-viz-table #cache-economics-table")
    assert has_element?(view, "[data-page-ask-context]")
  end

  defp reference_backend!(provider \\ :openai_codex, subscription \\ %{}) do
    account_id = Ecto.UUID.generate()
    id = "codex-" <> account_id

    backend = %Backend{
      id: id,
      provider: provider,
      codex_account_id: if(provider == :openai_codex, do: account_id),
      subscription: if(provider == :openai_codex, do: nil, else: subscription)
    }

    :ok = Registry.put_backend(backend)
    on_exit(fn -> Registry.delete_backend(id) end)

    id
  end

  test "a coding-plan subscription uses the ordinary provider API rates" do
    backend = reference_backend!(:zhipuai_coding_plan)
    assert {:ok, :zhipuai, rates, source} = SubscriptionReference.reference(backend, "glm-5.3")
    assert Decimal.gt?(rates["input"], 0)
    assert source =~ "zhipuai/glm-5.3"

    assert {:ok, plan_model} = LLMDB.model(:zhipuai_coding_plan, "glm-5.3")
    assert {:ok, plan_rates} = CatalogRates.token_rates(plan_model)
    assert Decimal.eq?(plan_rates["input"], 0)
  end

  test "subscription API comparison declines a backend without an API reference provider" do
    backend = reference_backend!(:unmapped_subscription, nil)

    assert {:error, :no_api_reference_provider} =
             SubscriptionReference.reference(backend, "unknown-model")
  end

  test "conditional OpenAI comparison selects request context and keeps unknown context unpriced" do
    codex = reference_backend!()
    generic = reference_backend!(:openai, %{})

    for {model, short, long} <- [
          {"gpt-6-luna", "0.00035", "0.05497"},
          {"gpt-6-sol", "0.007", "1.099404"}
        ] do
      usage = %{
        "input_tokens" => 1_000,
        "output_tokens" => 500,
        "input_includes_cached" => true,
        "usage_complete" => true
      }

      short_price = SubscriptionReference.price(codex, model, usage, %{})
      refute short_price.unpriced
      assert Decimal.eq?(short_price.cost_usd, Decimal.new(short))
      assert short_price.reference_source =~ "openai/#{model}"

      flex = SubscriptionReference.price(codex, model, usage, %{"service_tier" => "flex"})
      refute flex.unpriced
      assert Decimal.eq?(flex.cost_usd, Decimal.div(Decimal.new(short), 2))

      long_usage =
        %{
          usage
          | "input_tokens" => 272_001,
            "output_tokens" => 1_000
        }
        |> Map.put("cache_read_tokens", 1_000)

      long_price = SubscriptionReference.price(codex, model, long_usage, %{})
      refute long_price.unpriced
      assert Decimal.eq?(long_price.cost_usd, Decimal.new(long))

      assert %{unpriced: true, reference_error: :request_pricing_context_unknown} =
               SubscriptionReference.price(codex, model, usage)

      assert %{unpriced: true, reference_error: :pricing_context_unknown} =
               SubscriptionReference.price(generic, model, usage, %{})

      confirmed =
        SubscriptionReference.price(generic, model, usage, %{
          "api" => "responses",
          "service_tier" => "default",
          "regional_processing" => false
        })

      assert Decimal.eq?(confirmed.cost_usd, Decimal.new(short))

      assert %{unpriced: true, reference_error: :pricing_context_unknown} =
               SubscriptionReference.price(codex, model, usage, %{service_tier: "auto"})
    end
  end

  test "Anthropic subscription comparison prices a standard global Messages request" do
    backend = reference_backend!(:anthropic, %{})

    usage = %{
      "input_tokens" => 10_000,
      "output_tokens" => 1_000,
      "cache_read_tokens" => 50_000,
      "cache_write_5m_tokens" => 1_000,
      "cache_write_1h_tokens" => 3_000,
      "input_includes_cached" => false,
      "usage_complete" => true
    }

    # input 0.02 + output 0.01 + read 0.005 + 5m write 0.0025 + 1h write 0.012
    standard = SubscriptionReference.price(backend, "claude-sonnet-5-5", usage, %{})
    refute standard.unpriced
    assert Decimal.eq?(standard.cost_usd, Decimal.new("0.0495"))
    assert standard.reference_source =~ "anthropic/claude-sonnet-5-5"

    us =
      SubscriptionReference.price(backend, "claude-sonnet-5-5", usage, %{"inference_geo" => "us"})

    assert Decimal.eq?(us.cost_usd, Decimal.new("0.05445"))

    # Claude's rates never depend on request size, so a group of requests
    # sums to the same total as its requests priced one by one.
    grouped = SubscriptionReference.price(backend, "claude-sonnet-5-5", usage)
    assert Decimal.eq?(grouped.cost_usd, standard.cost_usd)

    no_writes = Map.drop(usage, ["cache_write_5m_tokens", "cache_write_1h_tokens"])

    assert Decimal.eq?(
             SubscriptionReference.price(backend, "claude-sonnet-5-5", no_writes, %{}).cost_usd,
             Decimal.new("0.035")
           )

    # Writes with no 5-minute/1-hour split cannot choose a cache rate.
    untyped = Map.put(no_writes, "cache_write_tokens", 4_000)

    assert %{unpriced: true, reference_error: :pricing_context_unknown} =
             SubscriptionReference.price(backend, "claude-sonnet-5-5", untyped, %{})
  end

  test "subscription workflow versions show catalog-only API equivalents and honest coverage", %{
    conn: conn
  } do
    at = DateTime.utc_now()
    backend = reference_backend!()

    v1 =
      request!(
        backend_id: backend,
        model: "gpt-4.1",
        dialect: "responses",
        cost_basis: "subscription_unallocated",
        application: "coding-agent",
        workflow: "repair",
        version: "v1",
        usage: %{
          "input_tokens" => 1_000_000,
          "output_tokens" => 500_000,
          "cache_read_tokens" => 200_000,
          "cache_write_tokens" => 0,
          "input_includes_cached" => true,
          "usage_complete" => true
        }
      )

    request!(
      backend_id: backend,
      model: "gpt-4.1",
      dialect: "responses",
      cost_basis: "subscription_unallocated",
      application: "coding-agent",
      workflow: "repair",
      version: "v1",
      usage: %{"input_tokens" => 100, "input_includes_cached" => true}
    )

    request!(
      backend_id: backend,
      model: "gpt-4.1",
      dialect: "responses",
      cost_basis: "subscription_unallocated",
      application: "coding-agent",
      workflow: "repair",
      version: "v2",
      usage: %{
        "input_tokens" => 500_000,
        "output_tokens" => 200_000,
        "cache_read_tokens" => 200_000,
        "input_includes_cached" => true,
        "usage_complete" => true
      }
    )

    [old, new] =
      SubscriptionValue.report(Filter.new(:requests), at)
      |> Enum.sort_by(& &1.version)

    assert old.requests == 2
    assert old.priced_requests == 1
    assert old.cache_reported == 1
    assert old.input == 800_000
    assert old.read == 200_000
    assert old.write == 0
    assert Decimal.eq?(old.estimated_usd, Decimal.new("5.7"))
    assert Decimal.eq?(old.average_usd, Decimal.new("5.7"))
    assert Enum.all?(old.line_items, &(&1.provenance == "catalog"))
    assert old.reference_provider == "openai"
    assert old.reference_source =~ "openai/gpt-4.1"
    assert new.priced_requests == 1
    assert Decimal.eq?(new.estimated_usd, Decimal.new("2.3"))

    {:ok, view, _html} = live(conn, ~p"/cache?workflow=repair")
    render_async(view, 5_000)
    assert has_element?(view, "#subscription-api-equivalent", "2/3 requests")
    assert has_element?(view, "#subscription-value-table", "v1")
    assert has_element?(view, "#subscription-value-table", "v2")
    assert has_element?(view, "#subscription-value-table", "Token rates and tiers")

    {:ok, request_view, _html} = live(conn, ~p"/requests/#{v1.id}")
    assert has_element?(request_view, "#panel-overview", "API-equivalent")
    assert has_element?(request_view, "#panel-overview", "installed API catalog token rates")
    assert has_element?(request_view, "#request-subscription-rates", "catalog source")
    assert Decimal.eq?(SubscriptionValue.request_estimate(v1).cost_usd, Decimal.new("5.7"))
    assert v1.cost_usd == nil
  end

  test "exclusive input keeps cached tiers separate and missing catalog rates stay unknown" do
    at = DateTime.utc_now()
    backend = reference_backend!()

    usage = %{
      "input_tokens" => 600_000,
      "output_tokens" => 100_000,
      "cache_read_tokens" => 300_000,
      "cache_write_5m_tokens" => 100_000,
      "cache_write_1h_tokens" => 100_000,
      "input_includes_cached" => false
    }

    costing =
      Pricing.reference_cost(
        usage,
        %{
          "input" => Decimal.new("2"),
          "output" => Decimal.new("10"),
          "cache_read" => Decimal.new("0.5"),
          "cache_write_5m" => Decimal.new("3"),
          "cache_write_1h" => Decimal.new("4")
        },
        "test-api-reference"
      )

    assert Decimal.eq?(costing.cost_usd, Decimal.new("3.05"))
    assert Enum.find(costing.line_items, &(&1.usage_type == "input")).tokens == 600_000

    request!(
      backend_id: backend,
      model: "gpt-4.1",
      cost_basis: "subscription_unallocated",
      workflow: "exclusive-input",
      usage: usage
    )

    request!(
      backend_id: backend,
      model: "subscription-unpriced-test-model",
      cost_basis: "subscription_unallocated",
      workflow: "exclusive-input",
      usage: %{
        "input_tokens" => 100,
        "output_tokens" => 20,
        "input_includes_cached" => false
      }
    )

    rows =
      Filter.new(:requests)
      |> Filter.put({:workflow, :eq, "exclusive-input"})
      |> SubscriptionValue.report(at)

    priced = Enum.find(rows, &(&1.model == "gpt-4.1"))
    missing = Enum.find(rows, &(&1.model == "subscription-unpriced-test-model"))

    assert priced.input == 600_000
    assert priced.write_5m == 100_000
    assert priced.write_1h == 100_000
    assert priced.estimated_usd == nil
    assert priced.unpriced_reason == :missing_api_rate
    assert missing.eligible == 1
    assert missing.priced_requests == 0
    assert missing.estimated_usd == nil
  end

  test "priced Anthropic charges and unallocated Codex usage stay separate", %{conn: conn} do
    anth_request =
      request!(
        backend_id: "cache-anthropic",
        model: "claude-test",
        dialect: "anthropic",
        usage: %{
          "input_tokens" => 100,
          "cache_read_tokens" => 700,
          "cache_write_5m_tokens" => 20
        },
        cost_usd: Decimal.new("0.002"),
        cost_line_items: [
          %{"usage_type" => "cache_read", "tokens" => 700, "usd" => "0.0007"},
          %{"usage_type" => "cache_write_5m", "tokens" => 20, "usd" => "0.0002"}
        ]
      )

    codex_request =
      request!(
        backend_id: "cache-codex",
        model: "gpt-test",
        dialect: "responses",
        cost_basis: "subscription_unallocated",
        usage: %{
          "input_tokens" => 1_000,
          "cache_read_tokens" => 900,
          "cache_write_5m_tokens" => 100,
          "input_includes_cached" => true
        }
      )

    request!(
      backend_id: "cache-codex",
      model: "gpt-test",
      dialect: "responses",
      cost_basis: "subscription_unallocated",
      usage: %{"input_tokens" => 300, "input_includes_cached" => true}
    )

    openai_request =
      request!(
        backend_id: "cache-openai",
        model: "gpt-api-test",
        dialect: "openai_chat",
        usage: %{
          "input_tokens" => 500,
          "cache_read_tokens" => 400,
          "cache_write_tokens" => 50,
          "input_includes_cached" => true
        },
        cost_usd: Decimal.new("0.003"),
        cost_line_items: [
          %{"usage_type" => "cache_read", "tokens" => 400, "usd" => "0.0004"},
          %{"usage_type" => "cache_write", "tokens" => 50, "usd" => "0.0003"}
        ]
      )

    request!(
      backend_id: "cache-translated",
      model: "local-test",
      dialect: "responses",
      egress_path: "req_llm",
      usage: %{
        "input_tokens" => 200,
        "cache_read_tokens" => 0,
        "cache_write_5m_tokens" => 0,
        "cache_write_1h_tokens" => 0
      }
    )

    rows = CacheEconomics.report(Filter.new(:requests))
    anth = Enum.find(rows, &(&1.backend == "cache-anthropic"))
    codex = Enum.find(rows, &(&1.backend == "cache-codex"))
    openai = Enum.find(rows, &(&1.backend == "cache-openai"))
    translated = Enum.find(rows, &(&1.backend == "cache-translated"))

    assert anth.observed == 1
    assert anth.hits == 1
    assert anth.read_tokens == 700
    assert Decimal.eq?(anth.read_usd, Decimal.new("0.0007"))
    assert Decimal.eq?(anth.write_5m_usd, Decimal.new("0.0002"))

    assert codex.requests == 2
    assert codex.observed == 1
    assert codex.read_tokens == 900
    assert codex.unpriced == 2
    assert codex.cost_basis == "subscription_unallocated"
    assert openai.read_tokens == 400
    assert openai.write_tokens == 50
    assert openai.write_5m_tokens == 0
    assert Decimal.eq?(openai.read_usd, Decimal.new("0.0004"))
    assert Decimal.eq?(openai.write_usd, Decimal.new("0.0003"))

    assert %{rows: [[50]]} =
             SQL.query!(
               Repo,
               "SELECT cache_write_tokens FROM ixq_requests WHERE id::text = $1",
               [openai_request.id]
             )

    assert translated.observed == 0

    {:ok, view, _html} = live(conn, ~p"/cache")
    render_async(view, 5_000)
    assert has_element?(view, "#cache-coverage", "3 of 5 requests")
    assert has_element?(view, "#cache-coverage", "60.0%")
    # The stored cost basis reads as what it means, never as the raw token.
    assert has_element?(view, "#cache-economics-table", "Subscription fee, not split per request")
    refute has_element?(view, "#cache-economics-table", "subscription_unallocated")
    assert has_element?(view, "#cache-economics-table", "cache-anthropic")
    assert has_element?(view, "#cache-economics-table", "cache-codex")
    assert has_element?(view, "#cache-economics-table", "cache-openai")
    assert has_element?(view, "#cache-controls", "OpenAI and Codex")

    {:ok, anth_view, _html} = live(conn, ~p"/requests/#{anth_request.id}")
    assert has_element?(anth_view, "#request-cache-charges", "Cache read")
    assert has_element?(anth_view, "#request-cache-charges", "Cache write, 5 min")

    {:ok, codex_view, _html} = live(conn, ~p"/requests/#{codex_request.id}")
    assert has_element?(codex_view, "#request-cache", "Subscription usage is recorded")
    refute has_element?(codex_view, "#request-cache-charges")
  end
end
