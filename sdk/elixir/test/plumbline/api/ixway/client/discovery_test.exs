defmodule Plumbline.Api.Ixway.Client.DiscoveryTest do
  use Plumbline.APICase, async: true

  public_api Ixway.Client.Discovery do
    @type error() ::
            :model_key_required
            | :invalid_endpoint
            | {:http_status, non_neg_integer()}
            | {:invalid_contract, atom()}
            | {:unsupported_dialect, String.t()}
            | {:model_not_compatible, String.t()}
            | {:transport, term()}
    @type result() :: %{
            status: :ok,
            endpoint: String.t(),
            version: String.t() | nil,
            contract_version: String.t() | nil,
            dialect: String.t() | nil,
            compatible_models: [String.t()],
            models: [map()],
            client_policy: map() | nil,
            default_model: String.t() | nil
          }
    @function check: 2
    @spec check(endpoint :: String.t(), model_key :: String.t(), options :: keyword()) ::
            {:ok, result()} | {:error, error()}
  end
end
