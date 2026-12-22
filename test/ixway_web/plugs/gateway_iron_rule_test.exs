defmodule IxwayWeb.Plugs.GatewayIronRuleTest do
  @moduledoc """
  The one rule that is more durable than any millisecond figure:

  > **Nothing on the request path may touch Postgres.**

  It held by construction and was enforced by nobody. Every other gateway test
  runs inside a `DataCase` sandbox checkout, so an added `Repo.one/2` on the
  hot path would succeed silently and the whole suite would stay green; the
  bench ratchet runs the loose CI profile, where a sandbox-pooled
  sub-millisecond query passes with room to spare. Review was the only
  backstop, and review does not run in CI.

  This attaches to Ecto's own query telemetry around a real proxied request
  and asserts the count is zero. It is the only thing in the repo that can
  fail when auth, budget, routing, capability filtering, pricing or settlement
  starts reading through to the database.

  Deliberately *not* asserting a latency number: a fast machine can hide a
  query, and the design failure is the query, at any speed.
  """

  use Ixway.DataCase, async: false

  import Plug.Test
  import Plug.Conn

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Pricing.Table
  alias IxwayWeb.Plugs.Gateway

  setup do
    on_exit(fn -> Observe.sync() end)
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

  # Counts Repo queries made *by this process* only. The observation plane is
  # a different process and is supposed to write — measuring globally would
  # count its work and make the assertion meaningless.
  defp count_queries(fun) do
    test_pid = self()
    handler_id = {__MODULE__, System.unique_integer([:positive])}

    :telemetry.attach(
      handler_id,
      [:ixway, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == test_pid, do: send(test_pid, {:repo_query, metadata[:query]})
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler_id)
    end

    drain_queries([])
  end

  defp drain_queries(acc) do
    receive do
      {:repo_query, query} -> drain_queries([query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp post(token, body, headers \\ []) do
    conn =
      :post
      |> conn("/v1/messages", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)

    headers
    |> Enum.reduce(conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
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

  describe "nothing on the request path touches Postgres" do
    setup do
      stub = StubProvider.start()
      configure!(stub)
      seed_prices!()
      {:ok, _key, token} = Keys.create_key(%{name: "iron-#{System.unique_integer([:positive])}"})
      Keys.warm_cache()
      %{token: token}
    end

    test "a successful streamed request issues zero queries", %{token: token} do
      queries =
        count_queries(fn -> assert post(token, chat_body("claude-iron-1")).status == 200 end)

      assert queries == [],
             "the request path queried Postgres #{length(queries)} time(s):\n" <>
               Enum.map_join(queries, "\n", &("  " <> &1))
    end

    test "an unknown key fails closed without a read-through", %{token: _token} do
      # Miss fails closed: a key absent from ETS is a 401, never a
      # read-through query. The read-through is the tempting fix precisely
      # when a key looks missing, so this is the branch worth pinning.
      queries =
        count_queries(fn ->
          assert post("ixk_definitely-not-a-key", chat_body("claude-iron-1")).status == 401
        end)

      assert queries == []
    end

    test "an unroutable model answers without a query", %{token: token} do
      queries =
        count_queries(fn -> assert post(token, chat_body("no-such-model")).status == 404 end)

      assert queries == []
    end

    test "the guard can actually fail" do
      # A test that counts to zero proves nothing unless something can make it
      # count higher. This is that control.
      queries = count_queries(fn -> Ixway.Repo.query!("SELECT 1") end)

      assert length(queries) == 1
    end
  end
end
