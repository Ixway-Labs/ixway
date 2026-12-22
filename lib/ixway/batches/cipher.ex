defmodule Ixway.Batches.Cipher do
  @moduledoc "Authenticated encryption for batch credentials, payloads and results, bound to their row and purpose."
  alias Ixway.Security.Keyring
  @domain "ixway/batches/v1"

  @doc "Encrypts a JSON value with its record context and embeds the encryption key version."
  @spec seal(term(), String.t()) :: binary()
  def seal(value, context) do
    case Keyring.seal(Jason.encode!(value), context, @domain) do
      {:ok, sealed} ->
        id = sealed.key_id

        <<2, byte_size(id), id::binary, sealed.nonce::binary, sealed.tag::binary,
          sealed.ciphertext::binary>>

      {:error, :encryption_key_unavailable} ->
        raise ArgumentError, "independent encryption keyring is unavailable"
    end
  end

  @doc "Authenticates the record context before decoding a current or legacy batch value."
  @spec open(binary(), String.t()) :: {:ok, term()} | {:error, term()}
  def open(<<1, nonce::binary-size(12), tag::binary-size(16), ciphertext::binary>>, context) do
    decode(%{nonce: nonce, tag: tag, ciphertext: ciphertext}, context)
  end

  def open(
        <<2, len, id::binary-size(len), nonce::binary-size(12), tag::binary-size(16),
          ciphertext::binary>>,
        context
      ),
      do: decode(%{key_id: id, nonce: nonce, tag: tag, ciphertext: ciphertext}, context)

  def open(_value, _context), do: {:error, :invalid_ciphertext}

  @doc "The stored key version; malformed bytes are reported without attempting a decrypt."
  @spec key_id(envelope :: term()) :: String.t()
  def key_id(<<1, _nonce::binary-size(12), _tag::binary-size(16), _ciphertext::binary>>),
    do: "legacy"

  def key_id(
        <<2, len, id::binary-size(len), _nonce::binary-size(12), _tag::binary-size(16),
          _ciphertext::binary>>
      ) do
    if id not in ["legacy", "invalid"] and Regex.match?(~r/^[a-zA-Z0-9_.-]{1,64}$/, id),
      do: id,
      else: "invalid"
  end

  def key_id(_), do: "invalid"

  defp decode(sealed, context) do
    with {:ok, plaintext} <- Keyring.open(sealed, context, @domain), do: Jason.decode(plaintext)
  end
end
