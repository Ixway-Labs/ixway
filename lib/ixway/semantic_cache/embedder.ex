defmodule Ixway.SemanticCache.Embedder do
  @moduledoc """
  Adapter for the bounded pre-flight embedding used after an exact miss.

  The metadata must name its artifact generation and the ixway-caused cost in
  micro-dollars so settlement can net it from any cache saving.
  """

  @callback embed(String.t()) ::
              {:ok, [float()], %{artifact_generation: String.t(), cost_micro: non_neg_integer()}}
              | {:error, term()}
end
