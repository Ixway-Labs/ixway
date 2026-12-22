defmodule Ixway.Pricing.RouteInspectorTest do
  # The Route inspector's reads: how a route prices on each path, the rate
  # per meter with its source, and the recorded traffic split by how it was
  # priced. How a route prices is settlement's own choice
  # (`Ixway.Pricing.Basis`), so settling a request here must agree with what
  # the inspector says.
  use Ixway.DataCase, async: false

  alias Ixway.Economics.{Tariff, Tariffs}
  alias Ixway.Gateway.{Keys, Registry, RoutingDecision}
  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, RequestRecord}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Pricing.{CatalogRates, RouteInspector, Seeder, Table}

  @opus %{backend: "ri-cloud", model: "ri-opus"}
  @sonnet %{backend: "ri-cloud", model: "ri-sonnet"}
  @glm %{backend: "ri-ollama", model: "ri-glm"}

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    old_tariffs = :ets.lookup(SettingsCache.table(), Tariffs.setting())

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "ri-cloud",
          engine: :cloud,
          dialect: :anthropic,
          base_url: "https://cloud.example",
          auth: :none,
          models: ["ri-opus", "ri-sonnet"]
        },
        %{
          id: "ri-anthropic",
          engine: :cloud,
          provider: :anthropic,
          dialect: :anthropic,
          base_url: "https://api.anthropic.com",
          auth: :none,
          models: ["claude-sonnet-5-5", "claude-haiku-5-5"]
        },
        %{
          id: "ri-ollama",
          engine: :ollama,
          dialect: :openai_chat,
          base_url: "http://127.0.0.1:11434",
          auth: :none,
          models: ["ri-glm"]
        }
      ],
      aliases: [],
      intents: [
        %{
          name: "ixway/ri-frontier-or-local",
          capability: :frontier,
          targets: [@opus, @sonnet, @glm]
        }
      ],
      baseline: nil
    )

    Registry.reload()
    # The price snapshot is global ETS: drop rows a rolled-back test left.
    Table.refresh()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      :ets.delete(SettingsCache.table(), Tariffs.setting())
      Enum.each(old_tariffs, &:ets.insert(SettingsCache.table(), &1))
    end)

    {:ok, _} = Settings.put(Tariffs.setting(), %{}, nil)
    :ok
  end

  defp row(model, meter, rate, attrs) do
    Map.merge(
      %{
        pattern: model,
        usage_type: meter,
        usd_per_million: rate,
        effective_from: ~U[2026-01-01 00:00:00Z],
        provenance: "catalog",
        source_ref: "llm_db test"
      },
      attrs
    )
  end

  defp tokens_tariff do
    {:ok, tariff} =
      Tariff.normalize(%{
        "currency" => "USD",
        "source" => "anthropic.com/pricing",
        "coverage" => "tokens",
        "effective_from" => "2026-01-01T00:00:00Z",
        "components" =>
          for {meter, rate} <- [{"input", "15"}, {"output", "75"}] do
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

    tariff
  end

  defp settle(target, candidates) do
    {:ok, key, _} = Keys.create_key(%{name: "ri-#{System.unique_integer([:positive])}"})
    body = %{"model" => target.model, "messages" => [%{"role" => "user", "content" => "Hi"}]}

    decision =
      Tariffs.capture(
        %RoutingDecision{candidates: candidates, selected: target},
        body,
        key
      )

    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    Observe.emit(%Envelope{
      key: key,
      ingress_dialect: :anthropic,
      egress_path: :passthrough,
      method: "POST",
      path: "/v1/messages",
      requested_at: now,
      completed_at: DateTime.add(now, 1, :second),
      request_ids: %{ours: id},
      requested_model: target.model,
      resolved_model: target.model,
      backend_id: target.backend,
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: Ecto.UUID.generate(), source: "client_header"},
      request_body: Jason.encode!(body),
      usage_override: %{
        "input_tokens" => 1000,
        "output_tokens" => 100,
        "input_includes_cached" => false,
        "usage_complete" => true
      },
      routing_decision: decision
    })

    Observe.sync()
    Repo.get!(RequestRecord, id)
  end

  describe "how a route prices on each path" do
    test "one tariff in a profile leaves its other cloud model expecting one" do
      {:ok, _} = Tariffs.save(@opus, tokens_tariff(), nil)

      # By name it is the price table, which has no rate for it here.
      assert RouteInspector.path(@sonnet, :by_name).kind == :price_table_unpriced

      assert %{kind: :tariff_missing, label: "Route price expected, none declared"} =
               RouteInspector.path(@sonnet, {:profile, "ixway/ri-frontier-or-local"})

      assert RouteInspector.path(@opus, :by_name).kind == :route_tariff_tokens

      # Settlement agrees: the profile's request to sonnet settles unpriced.
      settled = settle(@sonnet, [@opus, @sonnet, @glm])
      assert settled.unpriced
      assert settled.cost_basis == "tariff_missing"
    end

    test "an Ollama route previews the local pricing policy on either path" do
      for path <- [:by_name, {:profile, "ixway/ri-frontier-or-local"}] do
        assert %{kind: :price_table, label: label, detail: detail} =
                 RouteInspector.path(@glm, path)

        assert label == "Local tokens · $0.00 by policy"
        assert detail =~ "local pricing policy settles its requests at $0.00"
      end

      {:ok, _} = Settings.put("pricing.local_tokens", "unpriced")
      on_exit(fn -> :ets.delete(SettingsCache.table(), "pricing.local_tokens") end)

      assert %{kind: :price_table_unpriced, label: "Local tokens · no rate", detail: detail} =
               RouteInspector.path(@glm, :by_name)

      assert detail =~ "settle unpriced, never $0.00"

      settled = settle(@glm, [@glm])
      assert settled.unpriced
      assert settled.cost_usd == nil
    end
  end

  test "a route with no rate says why the catalogue left it unpriced" do
    # Refresh provider pricing declines this llm_db entry (its rates are banded
    # by prompt length). Which refusal comes first is catalogue data and
    # changes between llm_db releases, so the sentence is checked against the
    # catalogue's own reason.
    target = %{backend: "ri-anthropic", model: "claude-haiku-5-5"}
    {:error, reason} = "claude-haiku-5-5" |> anthropic_model() |> CatalogRates.standard()

    assert %{kind: :price_table_unpriced, label: "Price table · no rate", detail: detail} =
             RouteInspector.path(target, :by_name)

    assert detail =~ "Refresh provider pricing loads no rate for it: "
    assert detail =~ CatalogRates.explain(reason)

    loadable = %{backend: "ri-anthropic", model: "claude-sonnet-5-5"}
    assert %{detail: detail} = RouteInspector.path(loadable, :by_name)
    assert detail =~ "not loaded yet"
  end

  test "a loaded catalogue route names its metered fee and the modes it does not price" do
    model = anthropic_model("claude-sonnet-5-5")
    {:ok, _} = Seeder.run(models: [{"ri-anthropic", model}])
    target = %{backend: "ri-anthropic", model: "claude-sonnet-5-5"}

    assert %{kind: :price_table, detail: detail} = RouteInspector.path(target, :by_name)
    assert detail =~ "Web search is metered per search"
    assert detail =~ "Batch API"
    assert detail =~ "US-only inference"
    assert detail =~ "settles unpriced"
  end

  defp anthropic_model(id), do: Enum.find(LLMDB.models(:anthropic), &(&1.id == id))

  describe "rates per meter" do
    test "the row in force, its source and scope, and the rows it outranks" do
      {:ok, _} =
        Table.put_rows([
          row("ri-sonnet", "input", "3.00", %{backend_id: "ri-cloud"}),
          row("ri-sonnet", "input", "2.70", %{
            backend_id: "ri-cloud",
            provenance: "override",
            source_ref: "FIN-212"
          }),
          row("ri-sonnet", "output", "15.00", %{backend_id: "ri-cloud"})
        ])

      Table.refresh()
      rates = Map.new(RouteInspector.rates(@sonnet), &{&1.meter, &1})

      assert Decimal.equal?(rates["input"].rate, "2.70")
      assert rates["input"].provenance == "override"
      assert rates["input"].source_ref == "FIN-212"
      assert rates["input"].scope == :provider
      assert [%{provenance: "catalog"}] = rates["input"].outranked

      {:ok, resolved} = Table.resolve("ri-sonnet", "input", DateTime.utc_now(), "ri-cloud")
      assert resolved.row_id == rates["input"].row_id

      assert Decimal.equal?(rates["output"].rate, "15.00")
      refute Map.has_key?(rates, "cache_read")
    end

    test "standalone local meters show the policy's rate while unknown cloud meters remain unpriced" do
      rates = Map.new(RouteInspector.rates(@glm), &{&1.meter, &1})
      assert Decimal.equal?(rates["input"].rate, 0)
      assert rates["output"].provenance == "policy_zero"
      assert rates["output"].source_ref == "Local pricing policy: $0.00"

      {:ok, _} = Settings.put("pricing.local_tokens", "unpriced")
      on_exit(fn -> :ets.delete(SettingsCache.table(), "pricing.local_tokens") end)
      rates = Map.new(RouteInspector.rates(@glm), &{&1.meter, &1})
      assert rates["input"].rate == nil
      :ets.delete(SettingsCache.table(), "pricing.local_tokens")

      rates = Map.new(RouteInspector.rates(@sonnet), &{&1.meter, &1})
      assert rates["input"].rate == nil
      assert rates["output"].rate == nil
    end
  end

  test "recorded traffic is split by how each request was priced" do
    {:ok, _} =
      Table.put_rows([
        row("ri-sonnet", "input", "3.00", %{backend_id: "ri-cloud"}),
        row("ri-sonnet", "output", "15.00", %{backend_id: "ri-cloud"})
      ])

    Table.refresh()
    {:ok, _} = Tariffs.save(@opus, tokens_tariff(), nil)

    settle(@sonnet, [@sonnet])
    settle(@sonnet, [@opus, @sonnet])

    traffic =
      RouteInspector.traffic([@sonnet], DateTime.add(DateTime.utc_now(), -3600))[
        RouteInspector.key(@sonnet)
      ]

    assert traffic.requests == 2
    assert traffic.priced == 1
    assert traffic.unpriced == 1
    # 1000 × 3.00/1M + 100 × 15.00/1M
    assert Decimal.equal?(traffic.spend, "0.0045")

    assert Enum.map(traffic.split, &{&1.label, &1.requests}) == [
             {"price table", 1},
             {"unpriced · route price missing", 1}
           ]
  end

  test "requests the pricing policy costed are counted apart from Priced" do
    insert = fn attrs ->
      id = Ecto.UUID.generate()

      Repo.insert_all("gateway_requests", [
        Map.merge(
          %{
            id: Ecto.UUID.dump!(id),
            status: "ok",
            requested_at: DateTime.utc_now(),
            backend_id: "ri-cloud",
            resolved_model: "ri-sonnet",
            unpriced: false,
            baseline_cost_usd: Decimal.new("2.00"),
            idempotency_key: :crypto.hash(:sha256, id),
            chain_id: id,
            chain_seq: 1,
            row_hash: :crypto.hash(:sha256, id),
            inserted_at: DateTime.utc_now()
          },
          attrs
        )
      ])
    end

    insert.(%{
      cost_usd: Decimal.new("1.00"),
      cost_provenance: "catalog",
      saving_usd: Decimal.new("1.00")
    })

    insert.(%{
      cost_usd: Decimal.new("1.50"),
      cost_provenance: "estimated_api_equivalent",
      cost_basis: "estimated_api_equivalent"
    })

    insert.(%{
      cost_usd: Decimal.new(0),
      cost_provenance: "policy_zero",
      cost_basis: "policy_zero"
    })

    insert.(%{cost_usd: Decimal.new(0), cost_provenance: "local_default"})

    traffic =
      RouteInspector.traffic([@sonnet], DateTime.add(DateTime.utc_now(), -3600))[
        RouteInspector.key(@sonnet)
      ]

    assert traffic.requests == 4
    assert traffic.priced == 1
    assert traffic.policy == 3
    assert traffic.estimated == 1
    assert traffic.policy_zero == 2
    assert Decimal.equal?(traffic.estimated_spend, "1.50")

    # Priced spend, baseline and saving describe the same requests.
    assert Decimal.equal?(traffic.spend, "1.00")
    assert Decimal.equal?(traffic.baseline_priced, "2.00")
    assert Decimal.equal?(traffic.saving, "1.00")
    assert Decimal.equal?(traffic.baseline_policy, "6.00")

    assert "$0.00 local default · before the pricing policy" in Enum.map(
             traffic.split,
             & &1.label
           )
  end

  test "catalogue floors and refused billed modes are named in the split (ADR-0277)" do
    for basis <- ~w(catalog_partial catalog_mode_unpriced) do
      id = Ecto.UUID.generate()

      Repo.insert_all("gateway_requests", [
        %{
          id: Ecto.UUID.dump!(id),
          status: "ok",
          requested_at: DateTime.utc_now(),
          backend_id: "ri-cloud",
          resolved_model: "ri-sonnet",
          unpriced: true,
          cost_basis: basis,
          idempotency_key: :crypto.hash(:sha256, id),
          chain_id: id,
          chain_seq: 1,
          row_hash: :crypto.hash(:sha256, id),
          inserted_at: DateTime.utc_now()
        }
      ])
    end

    traffic =
      RouteInspector.traffic([@sonnet], DateTime.add(DateTime.utc_now(), -3600))[
        RouteInspector.key(@sonnet)
      ]

    assert Enum.sort(Enum.map(traffic.split, & &1.label)) == [
             "partial · a fee not metered",
             "unpriced · nonstandard billed mode"
           ]
  end
end
