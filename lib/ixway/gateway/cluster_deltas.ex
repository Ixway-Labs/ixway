defmodule Ixway.Gateway.ClusterDeltas do
  @moduledoc """
  Coalesced cross-node counter deltas: rate-limit admissions and settled
  tokens (ADR-0018), and budget spend.

  Each node enforces from its own ETS counters, and a peer learns another
  node's usage only through deltas. Those used to be one cluster-wide
  broadcast per event:

  - an `rpm_delta` for every admitted request on a key with an `rpm_limit`,
    sent from the request path;
  - a `tpm_delta` and a `spend_delta` for every settled request.

  Every node's `Ixway.Gateway.KeyCache` mailbox and PubSub shard therefore
  handled the whole cluster's request rate, so adding nodes added work to
  every node — and a remote `send` suspends the sender while the
  distribution buffer is busy, which put a slow peer's stall on the request
  path.

  Now an event adds to a local outbox with one `:ets.update_counter/4`, and
  `KeyCache` flushes the outbox as **one** broadcast every `interval_ms/0`.
  The flush takes each entry with `:ets.take/2`, so an add racing the flush
  lands in this flush or the next one, never neither.

  ## The staleness this trades for it

  A peer now sees another node's usage up to one interval later (plus
  delivery). The declared overshoot bound of node-local enforcement widens by
  what the other nodes admit in that interval: at 250 ms against a
  one-minute window, a fraction of a percent of a key's limit at any steady
  rate. Budgets move on the same interval; they were already
  settled-after-the-fact.
  """

  alias Ixway.Gateway.{Budget, RateLimit}

  @table :ixway_gateway_cluster_deltas
  @topic "ixway:gateway:cluster_deltas"
  @default_interval_ms 250

  @typedoc "What a delta counts. `:rpm` and `:tpm` are rate-limit counters, `:spend` is budget micro-USD."
  @type dimension :: :rpm | :tpm | :spend

  @type delta :: {dimension(), key_id :: binary(), window :: term(), amount :: pos_integer()}

  @doc "Names the node-local outbox for coalesced spend and rate counters."
  @spec table() :: atom()
  def table, do: @table

  @doc "Names the PubSub topic used to distribute each batch of counter deltas."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "How often `Ixway.Gateway.KeyCache` flushes the outbox, in milliseconds."
  @spec interval_ms() :: pos_integer()
  def interval_ms do
    :ixway
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:interval_ms, @default_interval_ms)
  end

  @doc false
  @spec create_table() :: atom()
  def create_table do
    :ets.new(@table, [
      :named_table,
      :set,
      :public,
      write_concurrency: :auto,
      decentralized_counters: true
    ])
  end

  @doc "Queues `amount` of `dimension` for `key_id`'s `window` for the next flush."
  @spec add(dimension(), key_id :: binary(), window :: term(), amount :: integer()) :: :ok
  def add(_dimension, _key_id, _window, amount) when amount <= 0, do: :ok

  def add(dimension, key_id, window, amount) when is_integer(amount) do
    entry = {dimension, key_id, window}
    :ets.update_counter(@table, entry, amount, {entry, 0})
    :ok
  end

  @doc """
  Takes everything queued and broadcasts it as one message. Returns what it
  took, which is `[]` when nothing was queued — and then nothing is sent.
  """
  @spec flush() :: [delta()]
  def flush do
    deltas =
      @table
      |> :ets.select([{{:"$1", :_}, [], [:"$1"]}])
      |> Enum.flat_map(&take/1)

    if deltas != [] do
      Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, {__MODULE__, node(), {:deltas, deltas}})
    end

    deltas
  end

  defp take(entry) do
    case :ets.take(@table, entry) do
      [{{dimension, key_id, window}, amount}] when amount > 0 ->
        [{dimension, key_id, window, amount}]

      _taken_or_empty ->
        []
    end
  end

  @doc "Applies a peer's flushed deltas to this node's counters."
  @spec apply_remote([delta()]) :: :ok
  def apply_remote(deltas) when is_list(deltas) do
    Enum.each(deltas, fn
      {:rpm, key_id, window, count} -> RateLimit.apply_delta(:rpm, key_id, window, count)
      {:tpm, key_id, window, tokens} -> RateLimit.apply_delta(:tpm, key_id, window, tokens)
      {:spend, key_id, window, micro_usd} -> Budget.record_spend(key_id, window, micro_usd)
      _unknown -> :ok
    end)
  end
end
