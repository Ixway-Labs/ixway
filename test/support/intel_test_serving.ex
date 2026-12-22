defmodule Ixway.IntelTestServing do
  @moduledoc """
  A weightless stand-in for the Bumblebee serving, for the distributed test:
  same wire contract — a list of strings in, `%{embedding: tensor}` per
  input out, results copied off the device backend before they cross nodes —
  with a seeded hash projection where the model would be. What the
  cluster test proves is the *seam* (named serving, `:pg` discovery, remote
  `batched_run` from a serving-less node); the model itself is exercised by
  a configured deployment, not CI.
  """

  @dims 8

  @doc "The serving. Runs the whole pipeline on whichever node hosts it."
  @spec serving() :: Nx.Serving.t()
  def serving do
    (&Nx.multiply(&1, 1.0))
    |> Nx.Serving.jit()
    |> Nx.Serving.client_preprocessing(fn texts ->
      {Nx.Batch.stack(Enum.map(texts, &tensorize/1)), length(texts)}
    end)
    |> Nx.Serving.client_postprocessing(fn {output, _server_info}, _count ->
      for row <- Nx.to_batched(output, 1), do: %{embedding: Nx.squeeze(row, axes: [0])}
    end)
    |> Nx.Serving.distributed_postprocessing(fn outputs ->
      Enum.map(outputs, fn %{embedding: embedding} ->
        %{embedding: Nx.backend_copy(embedding, Nx.BinaryBackend)}
      end)
    end)
  end

  @doc """
  Starts the serving on the calling node under the production name, hung off
  an `Agent` so it survives the `:erpc` process that asked for it (the
  fleet-cluster test's lease pattern).
  """
  @spec start_under_agent() :: {:ok, pid()}
  def start_under_agent do
    Agent.start(fn ->
      {:ok, pid} =
        Nx.Serving.start_link(serving: serving(), name: Ixway.Intel.Serving, batch_timeout: 10)

      pid
    end)
  end

  @doc "The deterministic pseudo-embedding for a text — assertable anywhere."
  @spec tensorize(text :: String.t()) :: Nx.Tensor.t()
  def tensorize(text) do
    <<seed::unsigned-integer-64, _rest::binary>> = :crypto.hash(:sha256, text)
    {vector, _key} = Nx.Random.normal(Nx.Random.key(seed), shape: {@dims})
    vector
  end
end
