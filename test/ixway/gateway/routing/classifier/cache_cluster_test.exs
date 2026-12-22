defmodule Ixway.Gateway.Routing.Classifier.CacheClusterTest do
  @moduledoc """
  Proves classifier verdicts cross a real BEAM cluster and a node that joins
  after a verdict was written receives the cache snapshot. Unit tests cover
  the message shapes; this test covers PubSub delivery and node lifecycle.

  Excluded from `mix test` because spawning peers is slow — run it with
  `mix test.distributed`.
  """

  use ExUnit.Case, async: false

  @moduletag :distributed
  @moduletag timeout: 120_000

  alias Ixway.Gateway.Routing.Classifier.Cache

  test "bounded snapshot batches and a live write converge onto peer-local ETS" do
    cluster = start_supervised!({LocalCluster, {2, applications: [:mix, :logger]}})
    {:ok, [first, second]} = LocalCluster.nodes(cluster)

    boot_ixway!(first)
    :ok = :erpc.call(first, Cache, :reset, [])

    entries =
      for number <- 1..(Cache.snapshot_batch_size() + 1) do
        session_id = "before-peer-boot-#{number}"
        verdict = {:ok, number / 100}

        assert :ok =
                 :erpc.call(first, Cache, :put, [
                   session_id,
                   "ixway/auto",
                   verdict,
                   :deferred
                 ])

        {session_id, verdict, cache_time(first, session_id)}
      end

    boot_ixway!(second)

    # The source remains live while the joining node applies its continuation
    # batches, so a regular PubSub write must converge alongside the snapshot.
    assert :ok =
             :erpc.call(first, Cache, :put, [
               "live-write",
               "ixway/auto",
               {:ok, 0.99},
               :blocking
             ])

    assert eventually(fn ->
             Enum.all?(entries, fn {session_id, verdict, written_at} ->
               :erpc.call(second, Cache, :lookup, [session_id, "ixway/auto"]) ==
                 {:ok, verdict, written_at, :deferred}
             end)
           end)

    assert eventually(fn ->
             match?(
               {:ok, {:ok, 0.99}, _written_at, :blocking},
               :erpc.call(first, Cache, :lookup, ["live-write", "ixway/auto"])
             ) and
               match?(
                 {:ok, {:ok, 0.99}, _written_at, :blocking},
                 :erpc.call(second, Cache, :lookup, ["live-write", "ixway/auto"])
               )
           end)

    # Once both peers have the same row, replacing it must still work on
    # both the originating writer and the recipient of the live update.
    [{session, _old_verdict, old_at} | _rest] = entries
    assert eventually(fn -> :erpc.call(second, System, :system_time, [:millisecond]) > old_at end)
    replacement = {:error, :timeout}

    assert :ok =
             :erpc.call(second, Cache, :put, [session, "ixway/auto", replacement, :blocking])

    updated_at = cache_time(second, session)
    assert updated_at > old_at

    assert eventually(fn ->
             :erpc.call(first, Cache, :lookup, [session, "ixway/auto"]) ==
               {:ok, replacement, updated_at, :blocking}
           end)
  end

  defp cache_time(peer, session_id) do
    case :erpc.call(peer, Cache, :lookup, [session_id, "ixway/auto"]) do
      {:ok, _verdict, written_at, _source} -> written_at
      :none -> nil
    end
  end

  defp boot_ixway!(peer) do
    # LocalCluster only starts Mix and Logger here, so load Swoosh before
    # restoring the test override. Loading it after the override would reset
    # its api client to the unavailable Hackney default.
    _ = :erpc.call(peer, Application, :load, [:swoosh])
    :ok = :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false])

    _stranded =
      :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])

    {:ok, _apps} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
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
