defmodule Ixway.Intel.Embedder.Serving do
  @moduledoc """
  The production embedder: `Nx.Serving.batched_run/2` against the named
  serving `Ixway.Intel.Serving`.

  `batched_run` tries the local registered process first and falls back to
  the cluster's `:pg` group (a named, cluster-addressable service) —
  so a proxy-only node with `serve: false` reaches a peer's serving with no
  code difference. A node that can reach no serving at all gets
  `{:error, :serving_unavailable}`, which the intel worker turns into a
  snooze: the serving being down is a fact about the moment, not the turn.

  Every call emits `[:ixway, :intel, :inference]` *before* dispatch. That
  event is the intel iron rule's tripwire (`IntelIronRuleTest`): counting
  attempts rather than successes means a request path that merely *tries* to
  reach the serving fails the test, present or not.
  """

  @behaviour Ixway.Intel.Embedder

  alias Ixway.Intel

  @serving Ixway.Intel.Serving

  @impl Ixway.Intel.Embedder
  def embed([]), do: {:ok, []}

  def embed(texts) when is_list(texts) do
    :telemetry.execute([:ixway, :intel, :inference], %{count: length(texts)}, %{})

    {micros, result} = :timer.tc(fn -> Nx.Serving.batched_run(@serving, texts) end)

    :telemetry.execute(
      [:ixway, :intel, :inference_stop],
      %{count: length(texts), duration_ms: div(micros, 1000)},
      %{}
    )

    {:ok, embeddings(result)}
  rescue
    # `Nx.Serving` registers its process name *before* `init/1` finishes, and
    # publishes the persistent term the client reads only at the end of it —
    # with the XLA compile in between. A call landing in that window finds
    # the name registered and the term missing, and `local_batched_run`
    # raises `ArgumentError` rather than exiting. Without this clause the
    # boot window would burn Oban attempts on a condition the worker is
    # designed to snooze through, which is a real window: tens of seconds
    # every boot, minutes with a cold XLA cache.
    error in ArgumentError ->
      # Only the "serving is still starting" ArgumentError degrades; anything
      # else raised from this call site is a real bug and keeps its stacktrace.
      if String.contains?(Exception.message(error), "could not find Nx.Serving") do
        {:error, :serving_unavailable}
      else
        reraise error, __STACKTRACE__
      end
  catch
    # :noproc — no serving registered anywhere; the rest — the peer serving
    # this call left, or died, mid-flight. All the same fact to a caller: no
    # answer right now, snooze and retry. A genuine crash *inside* the
    # serving (a shape the model rejects) is not in this list on purpose: it
    # should retry and then discard, not snooze forever.
    :exit, {reason, _call}
    when reason in [:noproc, :noconnection, :normal, :shutdown, :killed, :timeout] ->
      {:error, :serving_unavailable}

    :exit, {{:nodedown, _node}, _call} ->
      {:error, :serving_unavailable}

    :exit, {{:shutdown, _reason}, _call} ->
      {:error, :serving_unavailable}
  end

  @impl Ixway.Intel.Embedder
  def model_id, do: Keyword.fetch!(Intel.config(), :model_repo)

  @impl Ixway.Intel.Embedder
  def model_revision, do: Keyword.fetch!(Intel.config(), :model_revision)

  # Bumblebee servings answer a list input with a list of outputs and a
  # single input with one map; normalize to one tensor per text.
  defp embeddings(outputs) when is_list(outputs), do: Enum.map(outputs, & &1.embedding)
  defp embeddings(%{embedding: embedding}), do: [embedding]
end
