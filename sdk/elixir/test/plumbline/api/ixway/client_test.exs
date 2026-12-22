defmodule Plumbline.Api.Ixway.ClientTest do
  use Plumbline.APICase, async: true

  public_api Ixway.Client do
    @function doctor: 2
    @spec doctor(String.t(), String.t(), keyword()) ::
            {:ok, Ixway.Client.Discovery.result()} | {:error, Ixway.Client.Discovery.error()}
    @spec intent(keyword()) ::
            {:ok, Ixway.Client.Intent.t()} | {:error, Ixway.Client.Intent.error()}
    @spec intent!(keyword()) :: Ixway.Client.Intent.t()
  end
end
