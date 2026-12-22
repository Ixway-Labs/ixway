defmodule Ixway.Gateway.Routing.EconomicTest do
  use ExUnit.Case, async: false
  alias Ixway.Gateway.Intent
  alias Ixway.Gateway.Routing.{Economic, PlanCache}
  alias Ixway.Routing.Compiler

  @cheap %{backend: "local", model: "local-model"}
  @fast %{backend: "cloud", model: "cloud-model"}

  setup do
    PlanCache.reset()
    on_exit(&PlanCache.reset/0)
    :ok
  end

  test "economic plans neither require reserve facts nor rank reserved models" do
    intent = %{intent() | fallbacks: %{capacity: @fast}}
    now = System.system_time(:second)
    assert {:ok, plan} = Compiler.compile(intent, Enum.take(facts(), 1), now, now + 60)

    assert Enum.map(plan["facts"], & &1["target"]) == [
             %{"backend" => "local", "model" => "local-model"}
           ]

    PlanCache.put(intent.name, plan)
    context = %{intent: intent, request: %{input_tokens: 100, max_output_tokens: 100}}
    assert {:ranked, [@cheap], _} = Economic.rank(context, [@cheap], [])
  end

  test "identical facts compile byte-identically and replay ignores current prices" do
    intent = intent()
    now = System.system_time(:second)
    assert {:ok, plan} = Compiler.compile(intent, facts(), now, now + 600)
    assert {:ok, ^plan} = Compiler.compile(intent, facts(), now, now + 600)
    PlanCache.put(intent.name, plan)
    context = %{intent: intent, request: %{input_tokens: 100, max_output_tokens: 100}}
    assert {:ranked, [@cheap, @fast], record} = Economic.rank(context, [@fast, @cheap], [])
    PlanCache.reset()
    assert :fallback = Economic.rank(context, [@fast, @cheap], [])

    assert {:ranked, [@cheap, @fast], _} =
             Economic.replay(Jason.decode!(Jason.encode!(record)), context, [@fast, @cheap], [])

    assert {:ranked, [@fast, @cheap], _} =
             Economic.replay(
               Jason.decode!(Jason.encode!(record)),
               context,
               [@fast, @cheap],
               latency_usd_per_second: 1
             )
  end

  test "latency weight accounts for service time and queue delay" do
    intent = intent(latency_usd_per_second: 1)
    now = System.system_time(:second)
    {:ok, plan} = Compiler.compile(intent, facts(), now, now + 60)
    assert hd(hd(plan["buckets"])["scores"])["target"]["backend"] == "cloud"
  end

  test "account quota precedes cheap subscription cost and cannot fall through to API list prices" do
    now = System.system_time(:second)
    [cheap, api] = facts()

    subscription =
      Map.merge(cheap, %{
        "codex_account_id" => "owned-account",
        "request_cost_usd" => 0,
        "account_available" => true,
        "batch_account_available" => false
      })

    {:ok, plan} = Compiler.compile(intent(), [subscription, api], now, now + 60)
    PlanCache.put(intent().name, plan)

    context = %{
      intent: intent(),
      request: %{priority: :batch, input_tokens: 100, max_output_tokens: 100}
    }

    assert {:ranked, [@fast, @cheap], record} = Economic.rank(context, [@cheap, @fast], [])

    assert {:ranked, [@fast, @cheap], _} =
             Economic.replay(Jason.decode!(Jason.encode!(record)), context, [@cheap, @fast],
               latency_usd_per_second: 1
             )

    assert {:error, :incomplete_facts} =
             Compiler.compile(
               intent(),
               [Map.put(subscription, "request_cost_usd", nil), api],
               now,
               now + 60
             )
  end

  test "a declared first-token SLO precedes cost among otherwise eligible targets" do
    now = System.system_time(:second)
    [cheap, fast] = facts()

    {:ok, plan} =
      Compiler.compile(
        %{intent() | latency: 500},
        [Map.put(cheap, "ttft_ms", 1_000), fast],
        now,
        now + 60
      )

    assert hd(hd(plan["buckets"])["scores"])["target"]["backend"] == "cloud"
    assert List.last(hd(plan["buckets"])["scores"])["slo_breach"]
  end

  test "missing prices decline instead of assigning zero; expired plans decline" do
    now = System.system_time(:second)

    assert {:error, :incomplete_facts} =
             Compiler.compile(
               intent(),
               [Map.delete(hd(facts()), "input_per_mtok"), List.last(facts())],
               now,
               now + 1
             )

    {:ok, plan} = Compiler.compile(intent(), facts(), now - 2, now - 1)
    PlanCache.put(intent().name, plan)
    assert :error = PlanCache.get(intent().name)
  end

  test "price boundaries are half-open and hard-filtered candidates are never restored" do
    now = System.system_time(:second)
    {:ok, before} = Compiler.compile(intent(), facts(), now - 60, now)
    {:ok, after_plan} = Compiler.compile(intent(), Enum.reverse(facts()), now, now + 60)

    PlanCache.put(intent().name, %{
      "valid_from" => now - 60,
      "valid_until" => now + 60,
      "segments" => [before, after_plan]
    })

    assert {:ok, ^before} = PlanCache.get(intent().name, now - 1)
    assert {:ok, ^after_plan} = PlanCache.get(intent().name, now)
    PlanCache.put(intent().name, %{before | "valid_until" => now + 60})
    assert {:ranked, [@fast], _} = Economic.rank(%{intent: intent(), request: %{}}, [@fast], [])
  end

  defp intent(opts \\ []),
    do: %Intent{
      name: "ixway/economic-test",
      capability: :standard,
      targets: [@cheap, @fast],
      strategy: {Economic, opts}
    }

  defp facts do
    for {target, rate, tps} <- [{@cheap, 1, 10}, {@fast, 10, 100}] do
      %{
        "target" => %{"backend" => target.backend, "model" => target.model},
        "input_per_mtok" => rate,
        "output_per_mtok" => rate,
        "ttft_ms" => 100,
        "output_tps" => tps,
        "queue_wait_ms" => 0
      }
    end
  end
end
