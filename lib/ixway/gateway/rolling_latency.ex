defmodule Ixway.Gateway.RollingLatency do
  @moduledoc """
  ETS projection of recent, recorded backend/model performance. Reads never
  query the ledger. Streaming and non-streaming populations remain separate.
  Five successes and a sample in the last two minutes are required to rank;
  cold, expired and absent collectors return unknown. These are descriptive
  rolling means, not the separately gated trained latency predictor.
  """
  @table __MODULE__

  @doc "Creates the node-local table of recent latency measurements."
  @spec init_table() :: atom()
  def init_table, do: :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

  @doc "Writes the supplied latency summaries under their backend, model and stream keys."
  @spec publish(map()) :: :ok
  def publish(snapshot) do
    :ets.insert(@table, Map.to_list(snapshot))

    for {key, _} <- :ets.tab2list(@table),
        not Map.has_key?(snapshot, key),
        do: :ets.delete(@table, key)

    :ok
  end

  @doc "Copies the current latency table, including entries too old to guide routing."
  @spec snapshot() :: map()
  def snapshot do
    Map.new(:ets.tab2list(@table))
  rescue
    ArgumentError -> %{}
  end

  @doc "Returns recent statistics with enough samples or marks latency unknown."
  @spec lookup(String.t(), String.t(), boolean(), integer()) :: {:ok, map()} | :unknown
  def lookup(backend, model, stream, now \\ System.system_time(:second)) do
    case :ets.lookup(@table, {backend, model, stream}) do
      [{_, %{samples: n, last_sample_at: last, observed_at: observed} = stats}]
      when n >= 5 and last > now - 120 and last <= now and observed > now - 60 ->
        {:ok, stats}

      _ ->
        :unknown
    end
  rescue
    ArgumentError -> :unknown
  end
end
