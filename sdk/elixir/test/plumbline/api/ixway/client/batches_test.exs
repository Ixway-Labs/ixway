defmodule Plumbline.Api.Ixway.Client.BatchesTest do
  use Plumbline.APICase, async: true

  public_api Ixway.Client.Batches do
    @type result() :: {:ok, map()} | {:error, term()}
    @function cancel: 3
    @spec cancel(String.t(), String.t(), String.t(), keyword()) :: result()
    @function fetch: 3
    @spec fetch(String.t(), String.t(), String.t(), keyword()) :: result()
    @function result: 4
    @spec result(String.t(), String.t(), String.t(), String.t(), keyword()) :: result()
    @function submit: 3
    @spec submit(String.t(), String.t(), map(), keyword()) :: result()
  end
end
