defmodule IxwayWeb.Plugs.IntelIronRuleTest do
  @moduledoc """
  The sibling of `GatewayIronRuleTest`, enforcing ADR-0023's placement
  rule the same way that test enforces ADR-0004's:

  > `Nx.Serving` is **never** on the request path until complexity routing
  > is a deliberate, measured decision.

  Mechanism: every ixway inference call goes through
  `Ixway.Intel.Embedder.Serving`, which emits `[:ixway, :intel, :inference]`
  *before* dispatching — attempts, not successes, so a hot path that merely
  tries to reach an absent serving still fails here. The handler counts
  process-scoped, exactly like the Postgres rule: the intel Oban workers are
  *supposed* to run inference from their own processes, so a global count
  would be meaningless.

  Intel is fully configured for the run on purpose. A node with intel off
  trivially never infers; the claim worth pinning is that a *configured*
  node keeps inference off the proxied path.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Intel.Embedder
  alias Ixway.Observe
  alias Ixway.Pricing.Table
  alias IxwayWeb.Plugs.Gateway

  setup do
    on_exit(fn -> Observe.sync() end)

    original = Application.get_env(:ixway, Ixway.Intel)

    Application.put_env(:ixway, Ixway.Intel,
      embedder: :serving,
      model_repo: "sentence-transformers/all-MiniLM-L6-v2",
      model_revision: "1110a243fdf4706b3f48f1d95db1a4f5529b4d41",
      # No serving on this node: reaching for one at all is the violation
      # under test, and an attempt against no process still counts (the
      # event precedes dispatch).
      serve: false
    )

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Ixway.Intel, original),
        else: Application.delete_env(:ixway, Ixway.Intel)
    end)

    :ok
  end

  defp configure!(base_url) do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "stub",
          base_url: base_url,
          dialect: :anthropic,
          engine: :cloud,
          auth: :none,
          models: ["claude-iron-1"]
        }
      ],
      aliases: [%{name: "claude-iron-1", targets: [%{backend: "stub", model: "claude-iron-1"}]}],
      baseline: %{model: "claude-iron-1", effective_from: ~U[2026-01-01 00:00:00Z]},
      raw_capture: true
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)
  end

  defp seed_prices! do
    {:ok, _n} =
      Table.put_rows(
        for {usage_type, rate} <- [{"input", "1"}, {"output", "5"}, {"cache_read", "0.1"}] do
          %{
            pattern: "claude-iron-1",
            usage_type: usage_type,
            usd_per_million: rate,
            effective_from: ~U[2026-01-01 00:00:00Z],
            provenance: "catalog"
          }
        end
      )

    Table.refresh()
    :ok
  end

  # Counts inference attempts made *by this process* only — the worker tier
  # infers from its own processes and is supposed to.
  defp count_inference(fun) do
    test_pid = self()
    handler_id = {__MODULE__, System.unique_integer([:positive])}

    :telemetry.attach(
      handler_id,
      [:ixway, :intel, :inference],
      fn _event, measurements, _metadata, _config ->
        if self() == test_pid, do: send(test_pid, {:inference, measurements})
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler_id)
    end

    drain([])
  end

  defp drain(acc) do
    receive do
      {:inference, measurements} -> drain([measurements | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp post(token, body) do
    :post
    |> conn("/v1/messages", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> Gateway.call(Gateway.init([]))
  end

  defp chat_body(model) do
    Jason.encode!(%{
      "model" => model,
      "max_tokens" => 64,
      "stream" => true,
      "messages" => [%{"role" => "user", "content" => "hello"}]
    })
  end

  describe "no Nx.Serving call during a proxied request" do
    setup do
      stub = StubProvider.start()
      configure!(stub)
      seed_prices!()

      {:ok, _key, token} =
        Keys.create_key(%{name: "intel-iron-#{System.unique_integer([:positive])}"})

      Keys.warm_cache()
      %{token: token}
    end

    test "a successful streamed request attempts zero inference calls", %{token: token} do
      attempts =
        count_inference(fn -> assert post(token, chat_body("claude-iron-1")).status == 200 end)

      assert attempts == [],
             "the request path attempted #{length(attempts)} inference call(s)"
    end

    test "error paths attempt none either", %{token: token} do
      assert count_inference(fn ->
               assert post(token, chat_body("no-such-model")).status == 404
             end) == []

      assert count_inference(fn ->
               assert post("ixk_not-a-key", chat_body("claude-iron-1")).status == 401
             end) == []
    end

    test "the guard can actually fail" do
      # The control: an inference attempt from this process is counted even
      # though no serving exists to answer it.
      attempts =
        count_inference(fn ->
          assert Embedder.Serving.embed(["control"]) == {:error, :serving_unavailable}
        end)

      assert [%{count: 1}] = attempts
    end
  end
end
