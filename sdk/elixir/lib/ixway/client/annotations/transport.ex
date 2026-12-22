defmodule Ixway.Client.Annotations.Transport do
  @moduledoc "Transport boundary used by the serialized annotation client."

  @type options() :: term()

  @callback post(
              endpoint :: String.t(),
              credential :: String.t(),
              path :: String.t(),
              payload :: map(),
              options()
            ) :: :ok | {:error, term()}
end
