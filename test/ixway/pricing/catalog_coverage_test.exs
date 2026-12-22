defmodule Ixway.Pricing.CatalogCoverageTest do
  # What Refresh provider pricing loads from the installed llm_db catalogue for
  # the two providers most traffic reaches (ADR-0277). Each entry lists fees
  # (web search, file search, code interpreter) and billed-mode modifiers
  # (batch, US data residency, fast) beside its token prices. The seeder loads
  # the standard request's projection: token rates, TTL-conditioned cache
  # writes, the web search fee as a meter, and the rest set aside by name.
  # Length-banded rates still refuse. These tests flip red when a catalogue
  # release changes any of that, so the change is read before it is shipped.
  use ExUnit.Case, async: true

  alias Ixway.Pricing.CatalogRates

  # Descriptive keys reviewed under ADR-0277. llm_db's own selector never
  # reads `extra.pricing`; a new key may describe a charge no component
  # encodes, so it must be read before a model carrying it loads.
  @reviewed_extra_keys ~w(source_urls sources_checked_at long_context_premium)

  defp chat_models(provider) do
    for model <- LLMDB.models(provider),
        match?(%{execution: %{text: %{supported: true}}}, model) or
          match?(%{capabilities: %{chat: true}}, model),
        do: model
  end

  defp token_components?(model) do
    Enum.any?((model.pricing || %{})[:components] || [], &(&1[:kind] == "token"))
  end

  test "every current Claude model with token prices loads its standard request" do
    models = Enum.filter(chat_models(:anthropic), &token_components?/1)
    assert length(models) >= 15

    for model <- models, model.id != "claude-haiku-5-5" do
      assert {:ok, standard} = CatalogRates.standard(model), model.id

      for meter <- ~w(input output cache_read cache_write_5m cache_write_1h web_search) do
        assert Map.has_key?(standard.rates, meter), "#{model.id} lacks #{meter}"
      end

      refute Map.has_key?(standard.rates, "cache_write"), model.id
      assert {:mode, "api", "batch"} in standard.set_aside, model.id
      assert Decimal.eq?(standard.rates["web_search"], 10_000), model.id

      # The one-hour write is the catalogue's own formula: twice the input rate.
      assert Decimal.eq?(
               standard.rates["cache_write_1h"],
               Decimal.mult(standard.rates["input"], 2)
             ),
             model.id

      assert standard.derived["cache_write_1h"] =~ "token.input"
    end
  end

  test "a US-residency Claude model sets the residency modifier aside rather than refusing" do
    {:ok, model} = LLMDB.model(:anthropic, "claude-sonnet-5-5")
    assert {:ok, standard} = CatalogRates.standard(model)
    assert {:mode, "inference_geo", "us"} in standard.set_aside
    assert Decimal.eq?(standard.rates["input"], 2)
    assert Decimal.eq?(standard.rates["cache_write_5m"], Decimal.new("2.5"))
    assert Decimal.eq?(standard.rates["cache_write_1h"], 4)
  end

  test "fast mode is a billed-mode condition, not a refusal" do
    {:ok, model} = LLMDB.model(:anthropic, "claude-opus-5-5")
    assert {:ok, standard} = CatalogRates.standard(model)
    assert {:mode, "speed", "fast"} in standard.set_aside
  end

  test "length-banded and token-less Claude entries still refuse" do
    {:ok, haiku} = LLMDB.model(:anthropic, "claude-haiku-5-5")
    assert {:error, :conditional_rates} = CatalogRates.standard(haiku)

    tokenless = Enum.reject(chat_models(:anthropic), &token_components?/1)
    assert tokenless != []

    for model <- tokenless do
      assert {:error, :missing_rates} = CatalogRates.standard(model), model.id
    end
  end

  test "OpenAI flat token prices load with unmetered fees set aside" do
    {priced, tokenless} = Enum.split_with(chat_models(:openai), &token_components?/1)

    {banded, flat} =
      Enum.split_with(priced, fn model ->
        Enum.any?(model.pricing.components, fn component ->
          component[:kind] == "token" and
            is_map(get_in(component, [:applies_when, "input_tokens"]))
        end)
      end)

    # The pinned catalogue publishes flat rates for 49 models and length bands
    # for 11. A fee schedule by itself supplies no input or output rate.
    assert length(flat) >= 49
    assert Enum.any?(flat, &(&1.id == "gpt-4.1"))
    assert Enum.any?(tokenless, &(&1.id == "gpt-4"))
    assert Enum.any?(banded, &(&1.id == "gpt-6-sol"))

    for model <- tokenless do
      assert {:error, :missing_rates} = CatalogRates.standard(model), model.id
    end

    for model <- banded do
      assert {:error, :conditional_rates} = CatalogRates.standard(model), model.id
    end

    for model <- flat do
      assert {:ok, standard} = CatalogRates.standard(model), model.id
      assert Map.has_key?(standard.rates, "input"), model.id
      assert Map.has_key?(standard.rates, "web_search"), model.id
      assert {:fee, "file_search"} in standard.set_aside, model.id
      assert {:fee, "web_search_preview"} in standard.set_aside, model.id
      # Four catalogue components, one tool: one unmetered fee.
      assert Enum.count(standard.set_aside, &(&1 == {:fee, "code_interpreter"})) == 1, model.id
    end
  end

  test "the length-banded gpt-5.6 family still refuses" do
    banded = Enum.filter(chat_models(:openai), &String.starts_with?(&1.id, "gpt-5.6"))
    assert banded != []

    for model <- banded do
      assert {:error, :conditional_rates} = CatalogRates.standard(model), model.id
    end
  end

  test "every Claude extra.pricing key outside the reviewed set is on an entry that refuses anyway" do
    # A catalogue release adding a key to a loadable Claude entry turns this
    # red: read the key, then add it here and to `CatalogRates` or leave the
    # model refused.
    for model <- chat_models(:anthropic) do
      keys = Map.keys(get_in(model.extra || %{}, ["pricing"]) || %{})

      if keys -- @reviewed_extra_keys != [] do
        assert model.id == "claude-haiku-5-5",
               "#{model.id} carries unreviewed extra.pricing keys " <>
                 inspect(keys -- @reviewed_extra_keys)
      end
    end
  end

  test "an unreviewed extra.pricing key still refuses an otherwise loadable model" do
    {:ok, model} = LLMDB.model(:anthropic, "claude-sonnet-5-5")
    assert {:ok, _} = CatalogRates.standard(model)

    for extra <- [%{"dynamic" => true}, %{"discount" => 0.5}, %{"long_context_premium" => true}] do
      changed = %{
        model
        | extra: put_in(model.extra, ["pricing"], Map.merge(model.extra["pricing"], extra))
      }

      assert {:error, :unsupported_pricing_metadata} = CatalogRates.standard(changed),
             inspect(extra)
    end
  end

  test "the strict token reader still refuses every Anthropic model" do
    # `token_rates/1` serves the subscription API equivalent (ADR-0133,
    # ADR-0276), which evaluates the conditional catalogue instead.
    refused = for model <- chat_models(:anthropic), do: CatalogRates.token_rates(model)
    refute Enum.any?(refused, &match?({:ok, _}, &1))
  end

  test "every refusal reads as a sentence that says why" do
    for reason <- ~w(unsupported_component unsupported_pricing_metadata conditional_rates
                     derived_or_modified_rates excluded_cost_components unsupported_currency
                     missing_rates unsupported_meter ambiguous_meter unknown_catalog_model)a do
      sentence = CatalogRates.explain(reason)
      assert is_binary(sentence) and sentence != "", inspect(reason)
      refute sentence =~ "_", inspect(reason)
    end

    assert CatalogRates.explain(:conditional_rates) =~ "length"
  end

  test "set-aside fees and conditions read as words" do
    assert CatalogRates.set_aside_label({:fee, "code_interpreter"}) == "code interpreter"
    assert CatalogRates.set_aside_label({:mode, "api", "batch"}) == "Batch API"
    assert CatalogRates.set_aside_label({:mode, "inference_geo", "us"}) == "US-only inference"
    assert CatalogRates.set_aside_label({:mode, "speed", "fast"}) == "fast mode"
  end

  describe "published length bands" do
    alias Ixway.Economics.{Catalog, Tariff}

    test "every length-banded OpenAI model reads as two reference bands" do
      banded =
        for model <- chat_models(:openai),
            match?({:error, :conditional_rates}, CatalogRates.standard(model)),
            do: model

      assert Enum.any?(banded, &(&1.id == "gpt-6.2-astra"))

      for model <- banded do
        assert {:ok, %{threshold: 272_000, bands: [short, long]}} = CatalogRates.bands(model),
               model.id

        assert {short.bound, long.bound} == {:lte, :gt}

        for band <- [short, long], meter <- ~w(input output cache_read cache_write) do
          assert %Decimal{} = band.rates[meter], "#{model.id} #{meter}"
        end
      end
    end

    test "gpt-6.2-astra shows OpenAI's published schedule; settlement still refuses it" do
      {:ok, model} = LLMDB.model(:openai, "gpt-6.2-astra")
      assert {:ok, %{bands: [short, long]}} = CatalogRates.bands(model)

      assert Decimal.eq?(short.rates["input"], 8) and Decimal.eq?(short.rates["output"], 40)
      assert Decimal.eq?(long.rates["input"], 16) and Decimal.eq?(long.rates["output"], 60)
      assert Decimal.eq?(short.rates["cache_read"], Decimal.new("0.4"))
      assert Decimal.eq?(long.rates["cache_read"], Decimal.new("0.8"))
      # The billed modes stay out of the standard schedule, as standard/1 sets them aside.
      assert {:mode, "api", "batch"} in short.set_aside

      # The reference is display-only: the seeder and settlement read standard/1.
      assert {:error, :conditional_rates} = CatalogRates.standard(model)
    end

    test "the route tariff charges the shown band at 272,000 and 272,001 input tokens" do
      {:ok, model} = LLMDB.model(:openai, "gpt-6.2-astra")
      {:ok, %{bands: [short, long]}} = CatalogRates.bands(model)

      {:ok, proposal} =
        Catalog.propose(model, %{
          "source" => "reviewed-test-catalog",
          "effective_from" => "2026-09-25T00:00:00Z",
          "coverage" => "request"
        })

      {:ok, tariff} =
        Tariff.normalize(
          Map.put(proposal, "pricing_context", %{
            "api" => "responses",
            "service_tier" => "default",
            "regional_processing" => false
          })
        )

      usage = fn input ->
        %{
          "input_tokens" => input,
          "output_tokens" => 1_000,
          "input_includes_cached" => true,
          "usage_complete" => true
        }
      end

      expected = fn band, input ->
        band.rates["input"]
        |> Decimal.mult(input)
        |> Decimal.add(Decimal.mult(band.rates["output"], 1_000))
        |> Decimal.div(1_000_000)
      end

      assert Decimal.eq?(
               Tariff.cost(tariff, usage.(272_000), %{}).cost_usd,
               expected.(short, 272_000)
             )

      assert Decimal.eq?(
               Tariff.cost(tariff, usage.(272_001), %{}).cost_usd,
               expected.(long, 272_001)
             )

      # Without the billing context the tariff cannot choose; the total stays unknown.
      {:ok, bare} = Tariff.normalize(proposal)
      assert %{cost_usd: nil, unpriced: true} = Tariff.cost(bare, usage.(272_001), %{})
    end

    test "a flat-priced model and an unsupported condition have no bands" do
      {:ok, flat} = LLMDB.model(:openai, "gpt-4.1")
      assert {:ok, _} = CatalogRates.standard(flat)
      assert {:error, :conditional_rates} = CatalogRates.bands(flat)

      # A length-conditioned multiplier is not a pair of published rates.
      {:ok, haiku} = LLMDB.model(:anthropic, "claude-haiku-5-5")
      assert {:error, :conditional_rates} = CatalogRates.bands(haiku)

      # A second condition beside the length refuses, as standard/1 would.
      {:ok, astra} = LLMDB.model(:openai, "gpt-6.2-astra")

      regional =
        update_in(astra.pricing.components, fn components ->
          Enum.map(components, fn
            %{id: "token.input"} = c -> put_in(c, [:applies_when, "region"], "eu")
            c -> c
          end)
        end)

      assert {:error, :conditional_rates} = CatalogRates.bands(regional)
    end
  end
end
