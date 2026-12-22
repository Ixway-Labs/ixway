defmodule Ixway.Security.Keyring do
  @moduledoc """
  Independent, versioned encryption custody for durable application secrets.

  Configuration is `:encryption_keyring`: `:current` names a 32-byte master
  in `:keys`. New writes require that independent key. Legacy ciphertext can
  still use the endpoint root, or explicitly configured historical
  `:legacy_roots`, until the inventory and rotation remove all legacy rows.
  Neither configuration nor plaintext is included in error messages.
  """

  @type sealed :: %{key_id: String.t(), nonce: binary(), ciphertext: binary(), tag: binary()}

  @doc "Whether an independent current key is available for new encrypted writes."
  @spec available?() :: boolean()
  def available?, do: match?({:ok, _}, current_key("availability"))

  @doc "Refuses a write when independent encryption custody has not been configured."
  @spec require_key() :: :ok | {:error, :encryption_key_unavailable}
  def require_key, do: if(available?(), do: :ok, else: {:error, :encryption_key_unavailable})

  @doc "Encrypts bytes with a fresh nonce, retaining the caller's authenticated context."
  @spec seal(binary(), iodata(), String.t()) ::
          {:ok, sealed()} | {:error, :encryption_key_unavailable}
  def seal(plaintext, aad, domain) when is_binary(plaintext) do
    with {:ok, {id, key}} <- current_key(domain) do
      nonce = :crypto.strong_rand_bytes(12)

      {ciphertext, tag} =
        :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, plaintext, aad, true)

      {:ok, %{key_id: id, ciphertext: ciphertext, nonce: nonce, tag: tag}}
    end
  end

  @doc "Reads a named independent key or the explicitly supported legacy derivation."
  @spec open(map(), iodata(), String.t()) :: {:ok, binary()} | {:error, :invalid_ciphertext}
  def open(sealed, aad, domain) do
    sealed
    |> read_keys(domain)
    |> Enum.find_value({:error, :invalid_ciphertext}, fn key ->
      case :crypto.crypto_one_time_aead(
             :aes_256_gcm,
             key,
             sealed.nonce,
             sealed.ciphertext,
             aad,
             sealed.tag,
             false
           ) do
        :error -> nil
        plaintext -> {:ok, plaintext}
      end
    end)
  rescue
    _ -> {:error, :invalid_ciphertext}
  end

  @doc "The configured new-write key ID, without disclosing its material."
  @spec current_id() :: String.t() | nil
  def current_id, do: Keyword.get(config(), :current)

  defp current_key(domain) do
    id = current_id()

    case Map.get(Keyword.get(config(), :keys, %{}), id) do
      key when is_binary(id) and is_binary(key) and byte_size(key) == 32 ->
        if id not in ["legacy", "invalid"] and Regex.match?(~r/^[a-zA-Z0-9_.-]{1,64}$/, id),
          do: {:ok, {id, derive(key, domain, id)}},
          else: {:error, :encryption_key_unavailable}

      _ ->
        {:error, :encryption_key_unavailable}
    end
  end

  defp read_keys(%{key_id: id}, domain) when is_binary(id) do
    case Map.get(Keyword.get(config(), :keys, %{}), id) do
      key when is_binary(key) and byte_size(key) == 32 -> [derive(key, domain, id)]
      _ -> []
    end
  end

  defp read_keys(_legacy, domain) do
    if Keyword.get(config(), :allow_legacy_reads, true) do
      endpoint = Application.fetch_env!(:ixway, IxwayWeb.Endpoint)
      current_root = Keyword.fetch!(endpoint, :secret_key_base)
      configured = Keyword.get(config(), :legacy_roots, %{}) |> Map.values()
      [current_root | configured] |> Enum.uniq() |> Enum.map(&:crypto.hash(:sha256, [&1, domain]))
    else
      []
    end
  end

  defp derive(key, domain, id),
    do: :crypto.mac(:hmac, :sha256, key, ["ixway/encryption/v2", 0, id, 0, domain])

  defp config, do: Application.get_env(:ixway, :encryption_keyring, [])
end
