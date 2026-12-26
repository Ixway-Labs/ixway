defmodule Ixway.Gateway.RequestBody do
  @moduledoc """
  Decodes the gateway's JSON object without changing the relayed bytes.

  OTP's JSON decoder scans the large request strings on the ingress path.
  Its defaults differ from the previous Jason contract in two places: JSON
  null must decode to `nil`, and integer tokens retain Jason's length bound.
  Object keys remain binaries and duplicate members keep their first value.
  Only a complete object is accepted; arrays, scalars and trailing data are
  invalid requests.

  This decoder does not replace the ordered-object readers used for ledger
  hashing or any encoder. The gateway continues forwarding the original body.
  """

  alias Ixway.JSON.Object

  @spec decode(body :: binary()) :: {:ok, map()} | {:error, :invalid_json}
  defdelegate decode(body), to: Object

  @doc "Decodes the body, and again keeping the last of duplicate members when there are any."
  @spec decode_readings(body :: binary()) ::
          {:ok, first :: map(), last :: map() | nil} | {:error, :invalid_json}
  defdelegate decode_readings(body), to: Object
end
