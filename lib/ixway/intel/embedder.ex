defmodule Ixway.Intel.Embedder do
  @moduledoc """
  What the fingerprint pipeline needs from an embedding source: vectors, and
  the identity of the model that produced them.

  The identity callbacks exist because of ADR-0023 — an embedding without a
  model id and revision cannot become a fingerprint at all. Implementations:
  `Ixway.Intel.Embedder.Serving` (the real one, over the named `Nx.Serving`)
  and the test stub, configured as a bare module atom the way
  `Ixway.Observe.Extract` accepts backend modules.
  """

  @doc "Embeds each text; one tensor per input, in order."
  @callback embed(texts :: [String.t()]) :: {:ok, [Nx.Tensor.t()]} | {:error, term()}

  @doc "The model repository id this embedder serves."
  @callback model_id() :: String.t()

  @doc "The pinned revision of that model — a hash, never a branch name."
  @callback model_revision() :: String.t()
end
