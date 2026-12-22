defmodule Ixway.Client.Discovery do
  @moduledoc """
  Non-billable Ixway instance and model-compatibility discovery.

  `check/3` performs only `GET /.well-known/ixway` and authenticated `GET
  /v1/models`. It does not issue an inference request or call a provider.
  """

  alias Ixway.Client.Discovery.ReqTransport

  @dialects ~w(anthropic openai_chat responses)
  @models_path "/v1/models"

  @type result :: %{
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

  @type error ::
          :model_key_required
          | :invalid_endpoint
          | {:http_status, non_neg_integer()}
          | {:invalid_contract, atom()}
          | {:unsupported_dialect, String.t()}
          | {:model_not_compatible, String.t()}
          | {:transport, term()}

  @doc "Checks discovery and model compatibility without issuing inference."
  @spec check(endpoint :: String.t(), model_key :: String.t(), options :: keyword()) ::
          {:ok, result()} | {:error, error()}
  def check(endpoint, model_key, options \\ []) do
    dialect = normalize_dialect(options[:dialect])
    expected_model = options[:expect_model]
    transport = Keyword.get(options, :transport, {ReqTransport, []})

    with {:ok, endpoint} <- normalize_endpoint(endpoint),
         :ok <- validate_model_key(model_key),
         {:ok, instance} <- fetch(transport, endpoint, "/.well-known/ixway", nil),
         :ok <- validate_instance(instance),
         :ok <- validate_dialect(instance, dialect),
         :ok <- validate_models_url(instance),
         {:ok, catalogue} <- fetch(transport, endpoint, @models_path, model_key),
         {:ok, entries} <- catalogue_entries(catalogue),
         compatible <- compatible(entries, dialect),
         :ok <- validate_expected_model(compatible, expected_model) do
      {:ok,
       %{
         status: :ok,
         endpoint: endpoint,
         version: instance["version"],
         contract_version: instance["contract_version"],
         dialect: dialect,
         compatible_models: Enum.map(compatible, & &1["id"]),
         models: compatible,
         client_policy: catalogue["ixway_client"],
         default_model: default_model(compatible, catalogue["ixway_client"], dialect)
       }}
    end
  end

  defp default_model(
         entries,
         %{"default_profile" => %{"status" => "available", "id" => id}},
         _dialect
       ) do
    if Enum.any?(entries, &(&1["id"] == id)), do: id
  end

  defp default_model(_entries, %{"default_profile" => %{"status" => "unavailable"}}, _dialect),
    do: nil

  defp default_model(entries, _policy, dialect) do
    case Enum.filter(entries, &(dialect in Map.get(&1, "ixway_default_for", []))) do
      [entry] -> entry["id"]
      _ -> nil
    end
  end

  defp fetch({module, options}, endpoint, path, credential) do
    case module.get(endpoint, path, credential, options) do
      {:ok, 200, body} -> {:ok, body}
      {:ok, status, _body} -> {:error, {:http_status, status}}
      {:error, reason} -> {:error, {:transport, reason}}
    end
  end

  defp normalize_endpoint(endpoint) when is_binary(endpoint) do
    uri = endpoint |> String.trim() |> URI.parse()

    if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
         is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment) do
      {:ok, uri |> URI.to_string() |> String.trim_trailing("/")}
    else
      {:error, :invalid_endpoint}
    end
  end

  defp normalize_endpoint(_endpoint), do: {:error, :invalid_endpoint}

  # A descriptor is not permission to send the key to another route or origin
  # (`@host/...` concatenated to the endpoint would change the authority).
  defp validate_models_url(instance) do
    case Map.get(instance, "models_url") do
      nil -> :ok
      @models_path -> :ok
      _other -> {:error, {:invalid_contract, :models_url}}
    end
  end

  defp validate_model_key(value) when is_binary(value) and value != "", do: :ok
  defp validate_model_key(_value), do: {:error, :model_key_required}

  defp validate_instance(%{"product" => "ixway", "ingress_dialects" => dialects})
       when is_map(dialects),
       do: :ok

  defp validate_instance(_instance), do: {:error, {:invalid_contract, :instance}}

  defp normalize_dialect(nil), do: nil
  defp normalize_dialect(dialect) when is_atom(dialect), do: Atom.to_string(dialect)
  defp normalize_dialect(dialect), do: dialect

  defp validate_dialect(_instance, nil), do: :ok

  defp validate_dialect(%{"ingress_dialects" => dialects}, dialect)
       when dialect in @dialects do
    if Map.has_key?(dialects, dialect),
      do: :ok,
      else: {:error, {:unsupported_dialect, dialect}}
  end

  defp validate_dialect(_instance, dialect), do: {:error, {:unsupported_dialect, dialect}}

  defp catalogue_entries(%{"data" => entries}) when is_list(entries) do
    if Enum.all?(entries, &valid_entry?/1),
      do: {:ok, entries},
      else: {:error, {:invalid_contract, :models}}
  end

  defp catalogue_entries(_catalogue), do: {:error, {:invalid_contract, :models}}

  defp valid_entry?(%{"id" => id}) when is_binary(id), do: true
  defp valid_entry?(_entry), do: false

  defp compatible(entries, nil), do: entries

  defp compatible(entries, dialect) do
    Enum.filter(entries, &(dialect in Map.get(&1, "ixway_ingress_dialects", [])))
  end

  defp validate_expected_model(_entries, nil), do: :ok

  defp validate_expected_model(entries, expected_model) do
    if Enum.any?(entries, &(&1["id"] == expected_model)),
      do: :ok,
      else: {:error, {:model_not_compatible, expected_model}}
  end
end
