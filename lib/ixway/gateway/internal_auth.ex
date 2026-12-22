defmodule Ixway.Gateway.InternalAuth do
  @moduledoc """
  Per-boot authentication for same-node ixway-originated gateway calls.

  The bearer is random, memory-only, accepted only from loopback, and maps to
  an active role key already present in ETS. It removes plaintext virtual-key
  tokens from self-extraction configuration without inventing an unauthenticated
  local bypass: settlement still carries the durable role key and its budget.
  """

  use GenServer

  import Plug.Conn

  alias Ixway.Gateway.Keys

  @token_key {__MODULE__, :token}
  @roles ~w(extraction classification ask routing qualification intelligence_check)

  @doc "Installs a fresh in-memory bearer for loopback requests from this node."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc false
  @spec headers(String.t()) :: [{String.t(), String.t()}]
  def headers(role) when role in @roles do
    [
      {"x-ixway-internal-role", role},
      {"x-ixway-internal-token", :persistent_term.get(@token_key)}
    ]
  end

  @doc "Same-node proof that a batch attempt was rejected before any upstream dispatch."
  @spec dispatch_receipt(String.t()) :: String.t()
  def dispatch_receipt(nonce) do
    :crypto.mac(:hmac, :sha256, :persistent_term.get(@token_key), "batch-rejected:" <> nonce)
    |> Base.url_encode64(padding: false)
  end

  @doc false
  @spec authenticate(Plug.Conn.t()) ::
          {:ok, Ixway.Gateway.Key.t()} | :error | {:error, :authority_unavailable}
  def authenticate(conn) do
    with true <- loopback?(conn.remote_ip),
         [role] when role in @roles <- get_req_header(conn, "x-ixway-internal-role"),
         [presented] <- get_req_header(conn, "x-ixway-internal-token"),
         true <- secure_equal?(presented, :persistent_term.get(@token_key)),
         {:ok, key} <- Keys.key_for_role(role) do
      {:ok, key}
    else
      {:error, :authority_unavailable} -> {:error, :authority_unavailable}
      _failure -> :error
    end
  end

  @impl true
  def init(_opts) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    :persistent_term.put(@token_key, token)
    {:ok, %{}}
  end

  @impl true
  def terminate(_reason, _state) do
    :persistent_term.erase(@token_key)
    :ok
  end

  defp loopback?({127, _b, _c, _d}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  # ::ffff:127.x.x.x — IPv4 loopback on a dual-stack listener, which is how
  # every same-node call reaches a release bound to `::`.
  defp loopback?({0, 0, 0, 0, 0, 0xFFFF, high, _low}) when high in 0x7F00..0x7FFF, do: true
  defp loopback?(_address), do: false

  defp secure_equal?(left, right) when is_binary(left) and is_binary(right) do
    Plug.Crypto.secure_compare(:crypto.hash(:sha256, left), :crypto.hash(:sha256, right))
  end
end
