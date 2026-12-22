defmodule Ixway.IntelStubEmbedder do
  @moduledoc """
  Deterministic embedder for the fingerprint suite: no model, no serving —
  each text maps to a seeded pseudo-embedding derived from its bytes, so the
  pipeline's own properties (determinism, shape, redaction reaching the
  embedder) are testable without any model in the loop.

  Configured the way `Ixway.ExtractStubBackend` is — a bare module atom in
  the feature config — and it parks state in the calling process the same
  way: `texts/0` returns every text this process embedded, which is how the
  redaction test proves PII never reaches the embedding stage.

  Small dims on purpose: 16 is enough for every property and keeps the suite
  honest about not needing the real model's width.
  """

  @behaviour Ixway.Intel.Embedder

  @dims 16

  @impl Ixway.Intel.Embedder
  def embed(texts) do
    Process.put(:intel_stub_texts, seen() ++ texts)

    {:ok, Enum.map(texts, &pseudo_embedding/1)}
  end

  @impl Ixway.Intel.Embedder
  def model_id, do: "intel-stub"

  @impl Ixway.Intel.Embedder
  def model_revision, do: "stub-rev-1"

  @doc "Every text embedded from the calling process, in order."
  @spec seen() :: [String.t()]
  def seen, do: Process.get(:intel_stub_texts, [])

  @doc "Clears the per-process record."
  @spec reset() :: :ok
  def reset do
    Process.delete(:intel_stub_texts)
    :ok
  end

  @doc "The stub's embedding width."
  @spec dims() :: pos_integer()
  def dims, do: @dims

  defp pseudo_embedding(text) do
    <<seed::unsigned-integer-64, _rest::binary>> = :crypto.hash(:sha256, text)

    {vector, _key} = Nx.Random.normal(Nx.Random.key(seed), shape: {@dims})

    norm = vector |> Nx.multiply(vector) |> Nx.sum() |> Nx.sqrt()
    Nx.divide(vector, norm)
  end
end
