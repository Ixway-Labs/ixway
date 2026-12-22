defmodule Ixway.Gateway.CapabilityScores do
  @moduledoc """
  The one table the request path reads for a graded capability score
  (ADR-0084 decision 6).

  Keyed `{model_ref, task_class, complexity_level}` and holding the
  projection's answer: the trust-weighted percentile, its confidence, how many
  sources are behind it, the smallest sample any of them ran, whether the
  level was really measured, and how old the newest input is.

  ## It reads nothing

  No Postgres, no `Ixway.Capabilities.*`, no llm_db — the iron rule holds by
  construction rather than by exception, which is why ADR-0084 adds no
  `except` entry to `.reach.exs`. `Ixway.Capabilities.warm/0` is what fills
  it: an ordinary core module that reads `capability_current` and calls
  `replace_all/1`, from `Ixway.Capabilities.Refresher` at boot and again on
  every node when the fifteen-minute cron signals. A dev-env
  `mix ixway.capabilities.seed` is a *second node*, so the serving nodes'
  copies of this table are reached through the database and never directly.

  ## The `unstratified` fallback is the honest half

  `lookup/3` reads the level it was asked for. Absent one, it falls back to
  the `unstratified` row — a publisher that never labelled its items by
  difficulty measured *something*, and refusing to read it would leave the
  whole table unroutable for want of an axis almost nobody publishes. The
  answer then carries `stratified: false` and a confidence one notch lower,
  so a caller cannot mistake "we averaged over every difficulty" for "we
  measured this one".

  An empty table is the OSS default and answers `:none` to everything, which
  is exactly what an unenabled source should produce.
  """

  use GenServer

  @table __MODULE__.Scores

  @type level :: :trivial | :routine | :involved | :deep | :unstratified

  @type confidence :: :high | :medium | :low | :unknown

  @type score :: %{
          score: float(),
          confidence: confidence(),
          n_sources: non_neg_integer(),
          sample_n: pos_integer() | nil,
          stratified: boolean(),
          as_of: DateTime.t() | nil
        }

  # Worst to best. `downgrade/1` walks it, and `Ixway.Gateway.Routing.Capability`
  # compares a floor against it.
  @confidence_order [:unknown, :low, :medium, :high]

  @doc "The confidence vocabulary, least confident first."
  @spec confidence_order() :: [confidence()]
  def confidence_order, do: @confidence_order

  @doc "Starts the owner of the local projection of graded model capabilities."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The score for a model at a task class and level, or `:none`.

  One ETS read, or two when the stratified row is absent and the
  `unstratified` one answers instead. Accepts atoms or binaries for the class
  and the level: the intent declares atoms and the projection stores strings.
  """
  @spec lookup(
          model_ref :: String.t(),
          task_class :: atom() | String.t(),
          level :: atom() | String.t()
        ) :: {:ok, score()} | :none
  def lookup(model_ref, task_class, level) do
    class = to_string(task_class)
    wanted = to_string(level)

    case fetch(model_ref, class, wanted) do
      {:ok, score} -> {:ok, score}
      :none -> unstratified(model_ref, class, wanted)
    end
  end

  defp unstratified(_model_ref, _class, "unstratified"), do: :none

  defp unstratified(model_ref, class, _wanted) do
    case fetch(model_ref, class, "unstratified") do
      {:ok, score} ->
        {:ok, %{score | stratified: false, confidence: downgrade(score.confidence)}}

      :none ->
        :none
    end
  end

  defp fetch(model_ref, class, level) do
    case :ets.lookup(@table, {model_ref, class, level}) do
      [{_key, score}] -> {:ok, score}
      [] -> :none
    end
  rescue
    ArgumentError -> :none
  end

  @doc """
  Replaces every score in one step.

  Entries are `{{model_ref, task_class, complexity_level}, score}` with string
  keys. Replace rather than merge: the projection is rebuilt wholesale from
  the live rows of enabled sources, and a model whose last row was superseded
  has to *disappear* here, not linger as the last thing anyone wrote.
  """
  @spec replace_all([{{String.t(), String.t(), String.t()}, score()}]) :: :ok
  def replace_all(entries) when is_list(entries) do
    ensure_table()
    :ets.delete_all_objects(@table)
    :ets.insert(@table, entries)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Every score, for `mix ixway.capabilities.propose` and tests."
  @spec all() :: [{{String.t(), String.t(), String.t()}, score()}]
  def all do
    :ets.tab2list(@table)
  rescue
    ArgumentError -> []
  end

  @doc "Forgets every score. For tests and a deliberate operator reset."
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "One notch worse, floored at `:unknown`."
  @spec downgrade(confidence()) :: confidence()
  def downgrade(confidence) do
    case Enum.find_index(@confidence_order, &(&1 == confidence)) do
      nil -> :unknown
      index -> Enum.at(@confidence_order, max(index - 1, 0))
    end
  end

  @doc false
  @spec ensure_table() :: :ok
  def ensure_table do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def init(_opts) do
    ensure_table()
    {:ok, %{}}
  end
end
