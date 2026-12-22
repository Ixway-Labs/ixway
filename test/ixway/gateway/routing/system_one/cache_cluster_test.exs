defmodule Ixway.Gateway.Routing.SystemOne.CacheClusterTest do
  use Ixway.DataCase, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Gateway.Routing.SystemOne
  alias Ixway.Gateway.Routing.SystemOne.{Cache, CampaignCache}
  alias Ixway.Routing.Intelligence.{Archive, Campaign, CampaignEvent, Campaigns, Judgment, State}
  @moduletag :distributed
  @moduletag timeout: 120_000

  test "peers warm only live evidence, repair missed rows and recover a lost ETS owner" do
    session = "system-one-cluster-#{Ecto.UUID.generate()}"
    live = row(session, "live")
    offline = row(session <> "-offline", "offline")
    missed = row(session <> "-missed", "live")
    ids = [live.id, offline.id, missed.id]

    Sandbox.unboxed_run(Repo, fn ->
      Repo.insert!(live)
      Repo.insert!(offline)
    end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> Repo.delete_all(from j in Judgment, where: j.id in ^ids) end)
    end)

    cluster = start_supervised!({LocalCluster, {2, applications: [:mix, :logger]}})
    {:ok, [first, second]} = LocalCluster.nodes(cluster)
    Enum.each([first, second], &boot/1)
    assert eventually(fn -> cached?(first, live) and cached?(second, live) end)
    assert :none = :erpc.call(second, Cache, :lookup, [key(offline)])
    :ok = :erpc.call(second, Supervisor, :terminate_child, [Ixway.Supervisor, State])
    committed = Sandbox.unboxed_run(Repo, fn -> Repo.insert!(missed) end)
    assert :ok = State.publish(committed)
    assert eventually(fn -> cached?(first, missed) end)
    assert :none = :erpc.call(second, Cache, :lookup, [key(missed)])
    assert :ok = :erpc.call(second, State, :refresh, [])
    assert cached?(second, missed)
    {:ok, _} = :erpc.call(second, Supervisor, :restart_child, [Ixway.Supervisor, State])
    :ok = :erpc.call(second, Supervisor, :terminate_child, [Ixway.Supervisor, Cache])
    {:ok, _} = :erpc.call(second, Supervisor, :restart_child, [Ixway.Supervisor, Cache])
    assert :unavailable = :erpc.call(second, Cache, :lookup, [key(live)])
    :sweep = :erpc.call(second, Kernel, :send, [State, :sweep])
    assert eventually(fn -> cached?(second, live) and cached?(second, missed) end)
    changed = %{live | generation: "new-epoch"}
    assert :none = :erpc.call(second, Cache, :lookup, [key(changed)])
  end

  test "campaigns converge across peers, expire on control loss and archive missed serving evidence" do
    now = DateTime.utc_now()

    campaign = %Campaign{
      id: Ecto.UUID.generate(),
      intent: "ixway/lease-#{Ecto.UUID.generate()}",
      phase: "shadow",
      phase_started_at: now,
      config: Campaigns.defaults()
    }

    live = %{row("lease-#{Ecto.UUID.generate()}", "live") | campaign_id: campaign.id}

    Sandbox.unboxed_run(Repo, fn ->
      Repo.insert!(campaign)
      Repo.insert!(live)
    end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from j in Judgment, where: j.id == ^live.id)
        Repo.delete_all(from e in CampaignEvent, where: e.campaign_id == ^campaign.id)
        Repo.delete_all(from c in Campaign, where: c.id == ^campaign.id)
      end)

      Cache.reset()
      CampaignCache.replace([])
    end)

    cluster = start_supervised!({LocalCluster, {2, applications: [:mix, :logger]}})
    {:ok, peers} = LocalCluster.nodes(cluster)

    Enum.each(peers, fn peer ->
      boot(peer)
      :erpc.call(peer, Supervisor, :terminate_child, [Ixway.Supervisor, Campaigns])
      :erpc.call(peer, Supervisor, :restart_child, [Ixway.Supervisor, Campaigns])
    end)

    [first, second] = peers

    assert eventually(fn ->
             Enum.all?(
               peers,
               &match?({:ok, _}, :erpc.call(&1, CampaignCache, :lookup, [campaign.intent]))
             )
           end)

    assert eventually(fn -> cached?(second, live) end)
    :ok = :erpc.call(second, Supervisor, :terminate_child, [Ixway.Supervisor, Campaigns])
    :ok = :erpc.call(second, Supervisor, :terminate_child, [Ixway.Supervisor, State])

    Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, _} = Campaigns.transition(campaign.id, "stopped", 1, nil)
      assert {:ok, 1} = Archive.campaign(campaign.id, nil)
    end)

    assert eventually(fn ->
             :erpc.call(first, CampaignCache, :lookup, [campaign.intent]) == :none
           end)

    assert {:ok, _} = :erpc.call(second, CampaignCache, :lookup, [campaign.intent])
    # Exercise the actual lease after losing the control-plane owner. Poll a
    # state predicate so the check ends as soon as the lease expires.
    assert eventually(
             fn -> :erpc.call(second, CampaignCache, :lookup, [campaign.intent]) == :none end,
             System.monotonic_time(:millisecond) + 35_000
           )

    :erpc.call(second, State, :repair, [
      {~U[1970-01-01 00:00:00Z], "00000000-0000-0000-0000-000000000000"},
      "00000000-0000-0000-0000-000000000000"
    ])

    refute cached?(second, live)
    # The stale payload cannot undo an archive already seen on this node.
    :erpc.call(second, State, :publish, [live])
    refute cached?(second, live)
  end

  defp row(session, source) do
    now = DateTime.utc_now()
    id = Ecto.UUID.generate()

    %Judgment{
      id: id,
      claim_key: id,
      request_id: Ecto.UUID.generate(),
      session_id: session,
      intent: "ixway/cluster",
      generation: "generation",
      ask_hash: "ask",
      purpose: "answer",
      profile: "fixture",
      profile_revision: "revision",
      question_revision: "questions@1",
      provider: "endpoint",
      requested_model: "fixture-1",
      returned_model: "fixture-1",
      source: source,
      verdict: "escalate",
      source_requested_at: now,
      judged_at: now
    }
  end

  defp key(row),
    do: SystemOne.cache_key(nil, row.session_id, row.intent, row.generation, row.ask_hash)

  defp cached?(peer, row) do
    case :erpc.call(peer, Cache, :lookup, [key(row)]) do
      {:ok, %{"answer" => %{"judgment_id" => id}}} -> id == row.id
      _ -> false
    end
  end

  defp boot(peer) do
    _ = :erpc.call(peer, Application, :load, [:swoosh])
    :ok = :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false])
    _ = :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])
    {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
    :ok = :erpc.call(peer, Sandbox, :mode, [Repo, :auto])
    :ok = :erpc.call(peer, Application, :put_env, [:ixway, :warm_caches, true])
    :ok = :erpc.call(peer, Supervisor, :terminate_child, [Ixway.Supervisor, State])
    {:ok, _} = :erpc.call(peer, Supervisor, :restart_child, [Ixway.Supervisor, State])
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
        Process.send_after(self(), {:retry, ref}, 100)
        assert_receive {:retry, ^ref}, 1_000
        eventually(check, deadline)
    end
  end
end
