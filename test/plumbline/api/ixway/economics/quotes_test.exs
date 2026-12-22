defmodule Plumbline.Api.Ixway.Economics.QuotesTest do
  use Plumbline.APICase, async: true

  public_api Ixway.Economics.Quotes do
    @spec cap(claims :: map() | nil, amount :: term()) :: :ok | {:error, atom()}
    @spec current?(decision :: map(), key :: map()) :: boolean()
    @function economics: 2
    @spec economics(list(), map(), map() | nil) :: map()
    @spec issue(
            key :: map(),
            body :: map(),
            headers :: list(),
            decision :: map(),
            options :: map()
          ) ::
            {:ok, map(), map()} | {:error, atom()}
    @spec output_cap(body :: map()) :: pos_integer() | nil
    @spec request_hash(body :: map(), headers :: list()) :: String.t()
    @spec route_version(key :: map()) :: String.t()
    @spec scope_headers(headers :: list()) :: list()
    @spec validate(
            claims :: map(),
            key :: map(),
            body :: map(),
            headers :: list(),
            decision :: map()
          ) ::
            {:ok, map()} | {:error, atom()}
  end
end
