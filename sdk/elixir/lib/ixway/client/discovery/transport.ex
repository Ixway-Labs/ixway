defmodule Ixway.Client.Discovery.Transport do
  @moduledoc false

  @callback get(
              endpoint :: String.t(),
              path :: String.t(),
              credential :: String.t() | nil,
              options :: term()
            ) :: {:ok, non_neg_integer(), map()} | {:error, term()}
end
