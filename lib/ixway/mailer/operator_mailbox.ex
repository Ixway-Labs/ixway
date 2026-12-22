defmodule Ixway.Mailer.OperatorMailbox do
  @moduledoc """
  The standalone no-provider mail sink. Mail is kept in volatile, bounded
  node-local memory for retrieval by a trusted release-shell operator.
  """

  use GenServer
  use Swoosh.Adapter

  @ttl_ms :timer.minutes(5)
  @max_recipients 128
  @max_body_bytes 8_192
  @max_address_bytes 254

  @doc "Starts the bounded in-memory mail sink for standalone installations."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl Swoosh.Adapter
  def deliver(%Swoosh.Email{to: [{_, address}], text_body: body}, config)
      when is_binary(address) and byte_size(address) <= @max_address_bytes and
             is_binary(body) and byte_size(body) <= @max_body_bytes do
    call(
      {:deliver, String.downcase(address), body, Keyword.get(config, :preserve_existing, false)}
    )
  end

  def deliver(%Swoosh.Email{}, _config), do: {:error, :unsupported_message}

  @doc "Retrieves and removes the pending message for the given address."
  @spec take(address :: String.t()) :: {:ok, String.t()} | {:error, atom()}
  def take(address) when is_binary(address) and byte_size(address) <= @max_address_bytes do
    call({:take, String.downcase(address)})
  end

  def take(_address), do: {:error, :invalid_address}

  defp call(message) do
    GenServer.call(__MODULE__, message)
  catch
    :exit, _reason -> {:error, :mailbox_unavailable}
  end

  @impl GenServer
  def init(_opts) do
    schedule_expiry()
    {:ok, %{}}
  end

  @impl GenServer
  def handle_call({:deliver, address, body, preserve?}, _from, inbox) do
    now = System.monotonic_time(:millisecond)
    inbox = expire(inbox, now)

    cond do
      preserve? and Map.has_key?(inbox, address) ->
        {:reply, {:error, :mailbox_occupied}, inbox}

      map_size(inbox) < @max_recipients or Map.has_key?(inbox, address) ->
        {:reply, {:ok, %{}}, Map.put(inbox, address, {now + @ttl_ms, :binary.copy(body)})}

      true ->
        {:reply, {:error, :mailbox_full}, inbox}
    end
  end

  def handle_call({:take, address}, _from, inbox) do
    case Map.pop(expire(inbox, System.monotonic_time(:millisecond)), address) do
      {{_expires, body}, remaining} -> {:reply, {:ok, body}, remaining}
      {nil, remaining} -> {:reply, {:error, :no_mail}, remaining}
    end
  end

  @impl GenServer
  def handle_info(:expire, inbox) do
    schedule_expiry()
    {:noreply, expire(inbox, System.monotonic_time(:millisecond))}
  end

  @impl GenServer
  def format_status(status) do
    status
    |> Map.put(:state, :private_mailbox)
    |> Map.replace(:message, :filtered)
    |> Map.replace(:reason, :filtered)
    |> Map.replace(:log, [])
  end

  defp expire(inbox, now) do
    Map.reject(inbox, fn {_address, {expires, _body}} -> expires <= now end)
  end

  defp schedule_expiry, do: Process.send_after(self(), :expire, :timer.minutes(1))
end
