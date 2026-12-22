defmodule Plumbline.Api.Ixway.Client.IntentTest do
  use Plumbline.APICase, async: true

  public_api Ixway.Client.Intent do
    @struct [headers: :optional, model: :optional]
    @type error() :: {atom(), :invalid | :required | :unknown}
    @type t() :: %Ixway.Client.Intent{
            headers: %{required(String.t()) => String.t()},
            model: String.t()
          }
    @function new: 0
    @spec new(keyword()) :: {:ok, t()} | {:error, error()}
    @function new!: 0
    @spec new!(keyword()) :: t()
    @spec to_req_options(t()) :: keyword()
  end
end
