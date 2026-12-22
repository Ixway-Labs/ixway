defmodule Plumbline.Api.Ixway.Client.EconomicsTest do
  use Plumbline.APICase, async: true

  public_api Ixway.Client.Economics do
    @type result() :: {:ok, map()} | {:error, atom()}
    @function advice: 3
    @spec advice(String.t(), String.t(), map(), keyword()) :: result()
    @function evaluate: 3
    @spec evaluate(String.t(), String.t(), map(), keyword()) :: result()
    @function models: 2
    @spec models(String.t(), String.t(), keyword()) :: result()
    @function quote: 3
    @spec quote(String.t(), String.t(), map(), keyword()) :: result()
    @function receipt: 3
    @spec receipt(String.t(), String.t(), String.t(), keyword()) :: result()
  end
end
