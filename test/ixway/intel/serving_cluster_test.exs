defmodule Ixway.Intel.ServingClusterTest do
  @moduledoc """
  Distributed serving works across nodes. A peer hosts the named serving;
  this node — which deliberately runs none — reaches it through
  `Ixway.Intel.Embedder.Serving`, whose `batched_run` falls back to the
  `:pg` group the `nx` application maintains (a "named, cluster-addressable
  service, deployable on separate nodes from the proxy").

  The serving is `Ixway.IntelTestServing` — the Bumblebee wire contract with
  no weights, because what this test owns is the seam. Peers get `:nx` and
  `:exla` started explicitly; `:pg` membership propagates asynchronously
  after connect, so the first call is wrapped in a bounded retry paced by
  timers, never `Process.sleep`.
  """

  use ExUnit.Case, async: false

  @moduletag :distributed
  @moduletag timeout: 120_000

  alias Ixway.Intel.Embedder
  alias Ixway.IntelTestServing

  test "a node with no serving reaches a peer's through the named seam" do
    # Before any peer exists: unavailable, as a value, not an exit.
    assert Embedder.Serving.embed(["early"]) == {:error, :serving_unavailable}

    {:ok, cluster} = LocalCluster.start_link(1)
    {:ok, [peer]} = LocalCluster.nodes(cluster)

    {:ok, _apps} = :erpc.call(peer, Application, :ensure_all_started, [:nx])
    {:ok, _apps} = :erpc.call(peer, Application, :ensure_all_started, [:exla])
    {:ok, _agent} = :erpc.call(peer, IntelTestServing, :start_under_agent, [])

    # This node must not be serving — the point is the remote hop.
    refute Process.whereis(Ixway.Intel.Serving)

    assert {:ok, [alpha, beta]} = eventually_embed(["alpha", "beta"], 50)

    assert Nx.shape(alpha) == {8}
    assert_all_close(alpha, IntelTestServing.tensorize("alpha"))
    assert_all_close(beta, IntelTestServing.tensorize("beta"))

    # And the failure mode returns when the peer goes away.
    :ok = LocalCluster.stop(cluster)
    assert eventually_unavailable(50) == {:error, :serving_unavailable}
  end

  defp assert_all_close(left, right) do
    assert Nx.to_number(Nx.all_close(left, right, atol: 1.0e-5)) == 1,
           "tensors diverge: #{inspect(left)} vs #{inspect(right)}"
  end

  # `:pg` membership is eventually consistent after connect; retry on a
  # timer until the group has the peer. Bounded by the attempts, paced by
  # `assert_receive` — no sleeps.
  defp eventually_embed(_texts, 0), do: {:error, :pg_never_converged}

  defp eventually_embed(texts, attempts) do
    case Embedder.Serving.embed(texts) do
      {:ok, embeddings} ->
        {:ok, embeddings}

      {:error, :serving_unavailable} ->
        tick(100)
        eventually_embed(texts, attempts - 1)
    end
  end

  defp eventually_unavailable(0), do: {:error, :still_reachable}

  defp eventually_unavailable(attempts) do
    case Embedder.Serving.embed(["gone"]) do
      {:error, :serving_unavailable} ->
        {:error, :serving_unavailable}

      {:ok, _embeddings} ->
        tick(100)
        eventually_unavailable(attempts - 1)
    end
  end

  defp tick(ms) do
    ref = make_ref()
    Process.send_after(self(), {:tick, ref}, ms)
    assert_receive {:tick, ^ref}, ms + 1_000
  end
end
