defmodule Plumbline.Api.Ixway.Client.Annotations.TransportTest do
  use Plumbline.APICase, async: true

  public_api Ixway.Client.Annotations.Transport do
    @type options() :: term()
    @callback post(
                endpoint :: String.t(),
                credential :: String.t(),
                path :: String.t(),
                payload :: map(),
                options()
              ) :: :ok | {:error, term()}
  end
end
