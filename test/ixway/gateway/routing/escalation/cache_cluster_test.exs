defmodule Ixway.Gateway.Routing.Escalation.CacheClusterTest do
  @moduledoc """
  Proves escalation latches are a durable, live-only projection on actual
  peer-local ETS tables. The ordinary suite keeps cache warming off because
  its rows live in a SQL sandbox; this test commits uniquely-owned rows, then
  gives peers automatic sandbox checkouts solely so their boot warm can see
  them.
  """

  use Ixway.DataCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Gateway.{Registry, Router}
  alias Ixway.Gateway.Routing.Escalation
  alias Ixway.Gateway.Routing.Escalation.Cache
  alias Ixway.Observe.Routing.Escalation.{Judgment, State}

  @moduletag :distributed
  @moduletag timeout: 120_000

  test "a peer boot-warms durable latches and applies one-row publications" do
    prefix = "escalation-cluster-#{System.unique_integer([:positive])}"
    intent = "ixway/escalate"
    generation = "generation-#{prefix}"
    live_session = "#{prefix}-live"
    offline_session = "#{prefix}-offline"
    refresh_session = "#{prefix}-refresh"
    live_id = Ecto.UUID.generate()
    offline_id = Ecto.UUID.generate()
    refresh_id = Ecto.UUID.generate()

    # A peer has a separate connection pool, so a sandbox transaction owned
    # by this test process is invisible there. Persist only these exact rows
    # outside the box, and remove them by their IDs on exit.
    Sandbox.unboxed_run(Repo, fn ->
      insert_judgment!(live_id, live_session, intent, generation, "live")
      insert_judgment!(offline_id, offline_session, intent, generation, "offline")
    end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from j in Judgment, where: j.id in ^[live_id, offline_id, refresh_id])
      end)
    end)

    cluster = start_supervised!({LocalCluster, {2, applications: [:mix, :logger]}})
    {:ok, [first, second]} = LocalCluster.nodes(cluster)

    boot_ixway_with_warm_state!(first)
    boot_ixway_with_warm_state!(second)

    assert eventually(fn ->
             latched?(first, live_session, intent, generation, live_id) and
               latched?(second, live_session, intent, generation, live_id)
           end)

    # Offline forecasts are durable evaluator evidence, never live routing
    # state. A warm node must leave that key absent rather than treating any
    # escalating verdict as a latch.
    assert :none = :erpc.call(second, Cache, :lookup, [offline_session, intent, generation])

    published =
      Sandbox.unboxed_run(Repo, fn ->
        insert_judgment!(refresh_id, refresh_session, intent, generation, "live")
        Repo.get!(Judgment, refresh_id)
      end)

    # Publication carries only this committed row. Peers do not rescan the
    # durable history for every verdict; boot and sweeps remain the repair path.
    assert :ok = State.publish(published)

    assert eventually(fn ->
             latched?(first, refresh_session, intent, generation, refresh_id) and
               latched?(second, refresh_session, intent, generation, refresh_id)
           end)

    # Losing only the ETS owner requires another full warm, even though State
    # still carries its advanced repair cursors.
    :ok = :erpc.call(second, Supervisor, :terminate_child, [Ixway.Supervisor, Cache])
    {:ok, _} = :erpc.call(second, Supervisor, :restart_child, [Ixway.Supervisor, Cache])
    assert :unavailable = :erpc.call(second, Cache, :lookup, [live_session, intent, generation])
    :sweep = :erpc.call(second, Kernel, :send, [State, :sweep])

    assert eventually(fn ->
             latched?(second, live_session, intent, generation, live_id) and
               latched?(second, refresh_session, intent, generation, refresh_id)
           end)
  end

  test "a missed publication leaves peer routing unchanged until repair and epochs isolate old evidence" do
    session = "escalation-missed-#{System.unique_integer([:positive])}"
    id = Ecto.UUID.generate()
    cluster = start_supervised!({LocalCluster, {2, applications: [:mix, :logger]}})
    {:ok, peers = [first, second]} = LocalCluster.nodes(cluster)
    Enum.each(peers, &boot_ixway_with_warm_state!/1)
    Enum.each(peers, &configure_routing_peer/1)
    {:ok, intent} = :erpc.call(first, Registry, :intent, ["ixway/peer-escalation"])
    {Escalation, opts} = intent.strategy
    generation = :erpc.call(first, Escalation, :revision, [intent, opts])
    assert peer_route(first, session).selected.model == "peer-small"
    assert peer_route(second, session).selected.model == "peer-small"
    assert :none = :erpc.call(second, Cache, :lookup, [session, intent.name, generation])

    # Only State is unavailable; its independently supervised ETS cache stays
    # ready. This peer demonstrably misses the one-row PubSub publication.
    :ok = :erpc.call(second, Supervisor, :terminate_child, [Ixway.Supervisor, State])

    row =
      Sandbox.unboxed_run(Repo, fn ->
        insert_judgment!(id, session, intent.name, generation, "live")
        Repo.get!(Judgment, id)
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> Repo.delete_all(from j in Judgment, where: j.id == ^id) end)
    end)

    assert :ok = State.publish(row)
    assert eventually(fn -> peer_route(first, session).selected.model == "peer-large" end)
    assert peer_route(second, session).selected.model == "peer-small"
    assert :ok = :erpc.call(second, State, :refresh, [])
    repaired = peer_route(second, session)
    assert repaired.selected.model == "peer-large"
    assert repaired.strategy.replay.feature_values.judgment_id == id
    assert repaired.strategy.replay.feature_values.answer_request_id == row.request_id
    {:ok, _} = :erpc.call(second, Supervisor, :restart_child, [Ixway.Supervisor, State])
    assert peer_route(second, session).selected.model == "peer-large"

    for peer <- peers do
      configure_routing_peer(peer, call: :off)
      assert peer_route(peer, session).reason != :strategy
      configure_routing_peer(peer)
      assert peer_route(peer, session).selected.model == "peer-large"
      configure_routing_peer(peer, epoch: "new")
      fresh = peer_route(peer, session)
      assert fresh.selected.model == "peer-small"
      refute Map.has_key?(fresh.strategy.replay.feature_values, :judgment_id)
    end
  end

  defp configure_routing_peer(peer, overrides \\ []) do
    opts =
      Keyword.merge(
        [
          model: "peer-judge",
          prompt_file: Path.expand("priv/routing/escalation/prompt.md"),
          call: :deferred
        ],
        overrides
      )

    config = [
      backends: [
        %{
          id: "peer",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "http://127.0.0.1:1",
          auth: :none,
          models: ["peer-small", "peer-large"]
        }
      ],
      declared_capabilities: [
        %{backend: "peer", model: "peer-small", class: :standard, capabilities: [:completion]},
        %{backend: "peer", model: "peer-large", class: :frontier, capabilities: [:completion]}
      ],
      intents: [
        %{
          name: "ixway/peer-escalation",
          capability: :standard,
          mode: :enforce,
          pin: false,
          targets: [
            %{backend: "peer", model: "peer-small"},
            %{backend: "peer", model: "peer-large"}
          ],
          strategy: {Escalation, opts}
        }
      ]
    ]

    :ok = :erpc.call(peer, Application, :put_env, [:ixway, Ixway.Gateway, config])
    :ok = :erpc.call(peer, Registry, :reload, [])
  end

  defp peer_route(peer, session) do
    {:ok, decision} =
      :erpc.call(peer, Router, :route, ["ixway/peer-escalation", [session_id: session]])

    decision
  end

  defp insert_judgment!(id, session, intent, generation, source) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {1, nil} =
      Repo.insert_all(Judgment, [
        %{
          id: id,
          request_id: Ecto.UUID.generate(),
          session_id: session,
          intent: intent,
          generation: generation,
          source: source,
          verdict: "escalate",
          latency_ms: 7,
          judged_at: now,
          inserted_at: now,
          updated_at: now
        }
      ])
  end

  defp latched?(peer, session, intent, generation, id) do
    match?(
      {:ok, %{judgment_id: ^id, latency_ms: 7, judged_at: judged_at}}
      when is_binary(judged_at),
      :erpc.call(peer, Cache, :lookup, [session, intent, generation])
    )
  end

  defp boot_ixway_with_warm_state!(peer) do
    _ = :erpc.call(peer, Application, :load, [:swoosh])
    :ok = :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false])

    _stranded =
      :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])

    {:ok, _apps} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])

    # The peer's repo needs auto mode for State's asynchronous boot query;
    # only peers opt into it, keeping the primary test process sandboxed.
    :ok = :erpc.call(peer, Sandbox, :mode, [Repo, :auto])
    :ok = :erpc.call(peer, Application, :put_env, [:ixway, :warm_caches, true])
    :ok = :erpc.call(peer, Supervisor, :terminate_child, [Ixway.Supervisor, State])
    {:ok, _pid} = :erpc.call(peer, Supervisor, :restart_child, [Ixway.Supervisor, State])
    :ok
  end

  defp eventually(check), do: eventually(check, System.monotonic_time(:millisecond) + 20_000)

  defp eventually(check, deadline) do
    cond do
      check.() ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        false

      true ->
        ref = make_ref()
        Process.send_after(self(), {:retry, ref}, 250)
        assert_receive {:retry, ^ref}, 1_000
        eventually(check, deadline)
    end
  end
end
