defmodule Plumbline.Api.Ixway.ClientContractTest do
  use Plumbline.APICase, async: true

  public_api Ixway.ClientContract do
    @spec client() :: map()
    @spec client_json() :: binary()
    @spec economics_json() :: binary()
    @spec manifest() :: map()
    @spec streaming() :: map()
    @spec streaming_json() :: binary()
    @spec version() :: String.t()
  end
end
