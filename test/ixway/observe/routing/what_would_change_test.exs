defmodule Ixway.Observe.Routing.WhatWouldChangeTest do
  @moduledoc """
  "What would change" (ADR-0249 decision 5): an unsaved draft replayed over
  the decisions the **real router** recorded for its profile.

  The window is `Ixway.Observe.Routing.EvalTest`'s: a shadow `Stage`
  profile, two error loops and a settled turn in one session and two error
  loops in another, so Stage would escalate three of five and every request
  was dispatched to the efficient model. The capable model costs ten times
  as much, so moving three requests onto it is a cost change that is a
  number, not a rounding artefact. A third, local backend declares hardware
  and is in no recorded decision: a draft that adds it has a model the live
  profile never used.

  `async: false`: it reloads the gateway registry and the pricing ETS.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Economics.{Tariff, Tariffs}
  alias Ixway.Gateway.{Capability, IntentSessions, Keys, Registry, Router, RoutingDecision}
  alias Ixway.Gateway.Routing.{External, Stage}
  alias Ixway.Observe.Routing.{Eval, WhatWouldChange}
  alias Ixway.Pricing.{PriceRow, Table}

  @efficient %{backend: "local-a", model: "llama-3-8b"}
  @capable %{backend: "cloud-anthropic", model: "claude-3-5-haiku-20241022"}
  @gpu %{backend: "gpu-box", model: "qwen3-coder:30b"}

  @intent "ixway/what-would-change"
  @efficient_usd Decimal.new("0.0012")

  @backends [
    %{
      id: "local-a",
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:11434",
      engine: :ollama,
      models: ["llama-3-8b"],
      priority: 10
    },
    %{
      id: "cloud-anthropic",
      dialect: :anthropic,
      base_url: "https://api.anthropic.com",
      engine: :cloud,
      models: ["claude-3-5-haiku-20241022"],
      priority: 20
    },
    %{
      id: "gpu-box",
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:8000",
      engine: :vllm,
      location: :local,
      models: ["qwen3-coder:30b"],
      priority: 30,
      cost_model: %{
        idle_watts: 10,
        peak_watts: 100,
        usd_per_kwh: 0.20,
        capital_usd: 2_000,
        amortization_months: 36
      }
    }
  ]

  @capabilities [
    %{backend: "local-a", model: "llama-3-8b", class: :standard, capabilities: [:completion]},
    %{
      backend: "cloud-anthropic",
      model: "claude-3-5-haiku-20241022",
      class: :frontier,
      capabilities: [:completion]
    },
    %{backend: "gpu-box", model: "qwen3-coder:30b", class: :standard, capabilities: [:completion]}
  ]

  setup do
    {:ok, key, _token} = Keys.create_key(%{name: "wwc-#{System.unique_integer([:positive])}"})
    configure_intent()
    seed_prices()
    seed_window(key)
    %{key: key}
  end

  test "since-change replay respects the lookback and row cap with or without matching history",
       %{key: key} do
    session = seed_session()
    assert {:ok, decision} = Router.route(@intent, session_id: session, parsed_body: error_loop())
    old = DateTime.add(DateTime.utc_now(), -45, :day) |> DateTime.truncate(:second)

    Repo.insert!(%Ixway.Operator.SettingChange{
      setting_key: "gateway.topology",
      new_value: %{"value" => %{"intents" => [%{"name" => @intent}]}},
      source: "test",
      inserted_at: old
    })

    seed_decision(key, session, edits_landing(), 31 * 86_400)
    assert {:ok, recent} = WhatWouldChange.load(@intent, document(), :since_change)
    assert length(recent.results) == 5

    rows = for _ <- 1..501, do: decision_row(key, session, decision, 10)
    Repo.insert_all("gateway_requests", rows)

    assert {:ok, capped} = WhatWouldChange.load(@intent, document(), :since_change)
    assert length(capped.results) == 500
    Repo.delete_all(Ixway.Operator.SettingChange)
    assert {:ok, fallback} = WhatWouldChange.load(@intent, document(), :since_change)
    assert is_nil(fallback.since)
    assert length(fallback.results) == 500
  end

  describe "Eval.load/1 with a draft" do
    test "reserving a draft model cannot make it an ordinary replay destination" do
      draft = draft(fallbacks: %{safety: @capable}, mode: :enforce)
      assert {:ok, window} = Eval.load(intent: @intent, draft: draft)

      for result <- Eval.replay(window) do
        assert result.pool == [@efficient]
        refute result.head == @capable
      end
    end

    test "replays the draft's options and models, not the configured intent's" do
      draft = draft(strategy: {Stage, [capable: :frontier, efficient: :standard]}, mode: :enforce)

      assert {:ok, window} = Eval.load(intent: @intent, draft: draft)
      results = Eval.replay(window)

      assert length(results) == 5
      assert Enum.count(results, &(&1.head == @capable)) == 3
      assert Enum.all?(results, &(&1.pool == [@efficient, @capable]))
      assert Enum.all?(results, &(&1.estimated == []))
    end

    test "a model the record never saw joins the pool as an estimate, from its class" do
      draft = draft(targets: [@gpu, @efficient, @capable])

      assert {:ok, window} = Eval.load(intent: @intent, draft: draft)

      for result <- Eval.replay(window) do
        assert result.pool == [@gpu, @efficient, @capable]
        assert result.estimated == [@gpu]
      end
    end

    test "a model the draft drops leaves the pool" do
      assert {:ok, window} = Eval.load(intent: @intent, draft: draft(targets: [@capable]))
      assert Enum.all?(Eval.replay(window), &(&1.pool == [@capable] and &1.head == @capable))
    end

    test "the draft's own constraints apply to the pool" do
      draft = draft(targets: [@gpu, @efficient, @capable], residency: :local_only)

      assert {:ok, window} = Eval.load(intent: @intent, draft: draft)
      assert Enum.all?(Eval.replay(window), &(&1.pool == [@gpu, @efficient]))
    end

    test ":last reads the most recent decisions, in the window's order" do
      assert {:ok, all} = Eval.load(intent: @intent)
      assert {:ok, last} = Eval.load(intent: @intent, last: 2)

      assert Enum.map(last.rows, & &1.id) == all.rows |> Enum.take(-2) |> Enum.map(& &1.id)
    end

    test "replay/2 re-runs under another threshold without reading the window again" do
      assert {:ok, window} = Eval.load(intent: @intent, draft: draft(mode: :enforce))

      assert Enum.count(Eval.replay(window), &(&1.head == @capable)) == 3

      # A threshold no recorded confidence clears: every request falls to the
      # picker's default tier, the efficient one.
      high = Eval.replay(window, strategy_opts: [confidence_threshold: 0.999])
      assert Enum.all?(high, &(&1.head == @efficient))
    end
  end

  describe "summary/1" do
    test "counts switches, the cost change on priced requests, and the local share" do
      assert {:ok, prepared} = WhatWouldChange.load(@intent, document(mode: "enforce"), 500)
      summary = WhatWouldChange.summary(prepared)

      assert summary.decisions == 5
      assert summary.replayed == 5
      assert summary.switched == 3
      assert summary.unreplayed == []

      # Three requests at ten times the efficient price: +9x the efficient
      # cost each, and the two that stay cost what they cost.
      assert summary.cost.priced == 5
      assert Decimal.equal?(summary.cost.live_usd, Decimal.mult(@efficient_usd, 5))
      assert Decimal.equal?(summary.cost.delta_usd, Decimal.mult(@efficient_usd, 27))

      assert summary.local == %{of: 5, live: 5, draft: 2, moved: -3}

      assert [%{live: @efficient, draft: @capable, requests: 3, estimated?: false}] =
               summary.switches
    end

    test "Shadow sends every request to the first model in the draft's order" do
      document = document(targets: [@capable, @efficient])
      assert {:ok, prepared} = WhatWouldChange.load(@intent, document, 500)
      summary = WhatWouldChange.summary(prepared)

      assert summary.mode == :shadow
      assert summary.switched == 5
      assert [%{draft: @capable, requests: 5}] = summary.switches
    end

    test "a new hardware-priced local model is an estimate and outside the cost comparison" do
      document = document(targets: [@gpu, @efficient, @capable])
      assert {:ok, prepared} = WhatWouldChange.load(@intent, document, 500)
      summary = WhatWouldChange.summary(prepared)

      assert summary.switched == 5
      assert [%{backend: "gpu-box", class: :standard}] = summary.estimated
      assert [%{draft: @gpu, estimated?: true, delta_usd: nil}] = summary.switches
      # The hardware backend is not a per-token price: nothing is compared,
      # and nothing is charged as zero.
      assert summary.cost.priced == 0
      assert summary.cost.excluded == 5
      assert summary.local.draft == 5
    end

    test "a strategy that keeps per-model records cannot replay a model it never saw" do
      document =
        document(
          mode: "enforce",
          targets: [@gpu, @efficient, @capable],
          strategy: %{"module" => "Ixway.Gateway.Routing.Live", "opts" => %{}}
        )

      assert {:ok, prepared} = WhatWouldChange.load(@intent, document, 500)
      summary = WhatWouldChange.summary(prepared)

      assert summary.replayed == 0
      assert summary.unreplayed == [{:new_model_unrecorded, 5}]
    end

    test "External never replays, and says so" do
      refute WhatWouldChange.replayable?(External)
      assert WhatWouldChange.replayable?(Stage)
    end

    test "the threshold slider re-scores from what was recorded" do
      assert {:ok, prepared} = WhatWouldChange.load(@intent, document(mode: "enforce"), 500)

      assert %{key: :confidence_threshold, draft: 0.5, locked: false} = prepared.threshold
      assert %{count: count, bins: bins} = WhatWouldChange.summary(prepared).scores
      assert count == Enum.sum(bins)

      moved = WhatWouldChange.rethreshold(prepared, 0.999)
      assert moved.threshold.draft == 0.999
      assert WhatWouldChange.summary(moved).switched == 0
    end

    test "a strategy with no recorded score offers no threshold" do
      document = document(strategy: %{"module" => "Ixway.Gateway.Routing.Declared"})
      assert {:ok, prepared} = WhatWouldChange.load(@intent, document, 500)

      assert prepared.threshold == nil
      assert WhatWouldChange.summary(prepared).scores == nil
    end

    test "an invalid draft is refused with the topology's own message" do
      assert {:error, message} = WhatWouldChange.load(@intent, document(targets: []), 500)
      assert message =~ "target"
    end
  end

  describe "explain/2" do
    test "says where one request went, where the draft sends it, and why" do
      assert {:ok, prepared} = WhatWouldChange.load(@intent, document(mode: "enforce"), 500)
      [switched | _rest] = WhatWouldChange.requests(prepared)
      assert switched.switched?

      explained = WhatWouldChange.explain(prepared, switched.id)
      assert explained.live == @efficient
      assert explained.draft == @capable
      assert explained.why =~ "capable class"
    end

    test "a model new in the draft is explained as an estimate from its class" do
      document = document(mode: "enforce", targets: [@gpu, @efficient, @capable])
      assert {:ok, prepared} = WhatWouldChange.load(@intent, document, 500)

      %{id: id} =
        prepared |> WhatWouldChange.requests() |> Enum.find(&(&1.draft == @gpu))

      assert WhatWouldChange.explain(prepared, id).why =~ "new in the draft"
    end

    test "a request outside the window is nil" do
      assert {:ok, prepared} = WhatWouldChange.load(@intent, document(), 500)
      assert WhatWouldChange.explain(prepared, Ecto.UUID.generate()) == nil
    end
  end

  test "a tariff on another draft candidate excludes its untariffed cloud head" do
    Ixway.SettingsFixtures.preserve_settings([Tariffs.setting()])
    config = Application.fetch_env!(:ixway, Ixway.Gateway)

    cloud =
      config[:backends] |> Enum.find(&(&1.id == @capable.backend)) |> Map.put(:id, "other-cloud")

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.update!(config, :backends, &(&1 ++ [cloud]))
    )

    Registry.reload()
    other = %{@capable | backend: "other-cloud"}
    Capability.put(other.backend, other.model, [:completion], :declared, :frontier)

    {:ok, tariff} =
      Tariff.normalize(%{
        "currency" => "USD",
        "source" => "fixture.example/rates",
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

    assert {:ok, _} = Tariffs.save(other, tariff, nil)

    assert {:ok, prepared} =
             WhatWouldChange.load(@intent, document(targets: [@capable, other]), 500)

    summary = WhatWouldChange.summary(prepared)
    assert summary.replayed == 5
    assert summary.cost.priced == 0
    assert summary.cost.excluded == 5
  end

  ## Fixtures

  defp draft(overrides) do
    {:ok, intent} = Registry.intent(@intent)
    struct!(intent, overrides)
  end

  # The profile as the topology document spells it, as the editor stages it.
  defp document(overrides \\ []) do
    targets = Keyword.get(overrides, :targets, [@efficient, @capable])

    %{
      "name" => @intent,
      "capability" => "standard",
      "targets" => Enum.map(targets, &%{"backend" => &1.backend, "model" => &1.model}),
      "strategy" =>
        Keyword.get(overrides, :strategy, %{
          "module" => "Ixway.Gateway.Routing.Stage",
          "opts" => %{"capable" => "frontier", "efficient" => "standard"}
        }),
      "mode" => Keyword.get(overrides, :mode, "shadow"),
      "pin" => false
    }
  end

  defp configure_intent do
    original = Application.fetch_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: @backends,
      declared_capabilities: @capabilities,
      intents: [
        %{
          name: @intent,
          capability: :standard,
          targets: [@efficient, @capable],
          strategy: {Stage, [capable: :frontier, efficient: :standard]},
          mode: :shadow,
          pin: false
        }
      ]
    )

    :ok = Registry.reload()
    IntentSessions.reset()

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:ixway, Ixway.Gateway, value)
        :error -> Application.delete_env(:ixway, Ixway.Gateway)
      end

      :ok = Registry.reload()
      IntentSessions.reset()
    end)
  end

  defp seed_prices do
    exact = :ets.tab2list(:ixway_pricing_exact)
    wildcards = :persistent_term.get({Table, :wildcards}, %{})

    on_exit(fn ->
      :ets.delete_all_objects(:ixway_pricing_exact)
      :ets.insert(:ixway_pricing_exact, exact)
      :persistent_term.put({Table, :wildcards}, wildcards)
    end)

    rows =
      for {model, input, output} <- [
            {@efficient.model, "1.00", "2.00"},
            {@capable.model, "10.00", "20.00"},
            {@gpu.model, "0.10", "0.20"}
          ],
          {usage_type, rate} <- [{"input", input}, {"output", output}] do
        %{
          id: Ecto.UUID.generate(),
          pattern: model,
          usage_type: usage_type,
          usd_per_million: Decimal.new(rate),
          effective_from: ~U[2020-01-01 00:00:00Z],
          provenance: "catalog",
          inserted_at: DateTime.utc_now(:second),
          updated_at: DateTime.utc_now(:second)
        }
      end

    Repo.insert_all(PriceRow, rows)
    :ok = Table.refresh()
  end

  defp seed_window(key) do
    session_a = seed_session()
    session_b = seed_session()

    seed_decision(key, session_a, edits_landing(), 500)
    seed_decision(key, session_a, error_loop(), 400)
    seed_decision(key, session_a, edits_landing(), 300)
    seed_decision(key, session_b, error_loop(), 200)
    seed_decision(key, session_b, error_loop(), 100)
  end

  defp seed_decision(key, session, body, age) do
    assert {:ok, decision} = Router.route(@intent, session_id: session, parsed_body: body)
    Repo.insert_all("gateway_requests", [decision_row(key, session, decision, age)])
  end

  defp decision_row(key, session, decision, age) do
    unique = System.unique_integer([:positive])

    %{
      id: Ecto.UUID.dump!(Ecto.UUID.generate()),
      virtual_key_id: Ecto.UUID.dump!(key.id),
      session_id: session,
      session_source: "client_header",
      derived_session_id: Ecto.UUID.dump!(session),
      derived_at: DateTime.utc_now(),
      resolved_model: @efficient.model,
      backend_id: @efficient.backend,
      ingress_dialect: "anthropic",
      status: "ok",
      requested_at: DateTime.add(DateTime.utc_now(), -age, :second),
      usage: %{"input_tokens" => 1_000, "output_tokens" => 100},
      cost_usd: @efficient_usd,
      request_class: "main",
      in_thread: true,
      unpriced: false,
      interrupted: false,
      policy_source: "test",
      routing_decision: RoutingDecision.to_map(decision),
      idempotency_key: :crypto.hash(:sha256, "wwc-#{unique}"),
      chain_id: "wwc-#{unique}",
      chain_seq: 1,
      row_hash: :crypto.hash(:sha256, "wwc-row-#{unique}"),
      hash_version: 1,
      first_block_hash: :crypto.hash(:sha256, "wwc-block-#{unique}"),
      inserted_at: DateTime.utc_now()
    }
  end

  defp seed_session do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    Repo.insert_all("sessions", [
      %{
        id: Ecto.UUID.dump!(id),
        source: "client_header",
        started_at: now,
        last_seen_at: now,
        request_count: 1,
        inserted_at: now,
        updated_at: now
      }
    ])

    id
  end

  defp result_block(text) do
    %{
      "role" => "user",
      "content" => [%{"type" => "tool_result", "tool_use_id" => "t", "content" => text}]
    }
  end

  defp use_block(name) do
    %{
      "role" => "assistant",
      "content" => [%{"type" => "tool_use", "id" => "t", "name" => name, "input" => %{}}]
    }
  end

  defp error_loop do
    calls =
      Enum.flat_map(1..5, fn _ ->
        [use_block("Bash"), result_block("Traceback (most recent call last):\n  ValueError")]
      end)

    %{"model" => @intent, "messages" => calls}
  end

  defp edits_landing do
    %{
      "model" => @intent,
      "messages" => [
        use_block("Edit"),
        result_block("ok"),
        use_block("Edit"),
        result_block("====== 5 passed in 0.12s ======")
      ]
    }
  end
end
