defmodule Ixway.Capabilities do
  @moduledoc """
  Graded model capability, seeded from benchmark publishers with provenance
  (ADR-0084).

  `Ixway.Gateway.Capability` answers "can this model call a tool on this
  backend". This answers the graded sibling — "how well does it do
  `code_repair` work at `involved`" — and answers it as a **percentile within
  a cohort**, never as a raw score, because a pass rate and an Elo are not
  the same kind of number (ADR-0084 decision 2).

  ## Namespace: `Ixway.Capabilities`, not `Ixway.Gateway`

  Same reasoning `Ixway.Observe.ObservedModels` gives. Everything here reads
  Postgres, and `.reach.exs` forbids exactly that under `Ixway.Gateway.*`.
  What crosses back into the gateway is `warm/0` calling
  `Ixway.Gateway.CapabilityScores.replace_all/1` — an ETS write, which those
  rules never touched — so ADR-0084 adds no `except` entry.

  ## Nothing here is on by default

  Every `capability_sources` row ships `enabled: false`. A source has *terms*,
  and accepting them is the operator's obligation rather than the project's,
  so `mix ixway.capabilities.seed` ingests rows regardless — stored,
  superseding, inert — prints the licence and attribution text, and turns the
  source on only under `--enable`. With no source enabled the projection is
  empty, the ETS table is empty, and a named `Capability` strategy falls back
  on every decision. That is the OSS default and it changes nothing.

  ## The table proposes; it never declares

  `Ixway.Gateway.Capability.put/5` is not called from anywhere under this
  namespace, and no table here carries a `class` column.
  `mix ixway.capabilities.propose` prints what a model's percentile band
  *would* suggest, with its sources beside it, for an operator to copy into
  `declared_capabilities` or not (ADR-0084 decision 8).
  """

  import Ecto.Query

  require Logger

  alias Ixway.Capabilities.{Aliases, Current, ModelAlias, Projection, Score, SeedWorker, Source}
  alias Ixway.Gateway.{CapabilityScores, ModelCatalog}
  alias Ixway.Repo

  @task_classes ~w(
    code_synthesis code_repair code_edit agentic_tool_use
    reasoning_analysis prose_docs instruction_following
  )

  @complexity_levels ~w(trivial routine involved deep unstratified)

  @provenances ~w(measured_external vendor_reported derived observed unknown)

  @confidences ~w(high medium low unknown)

  @topic "ixway:capabilities"

  @adapters %{
    "epoch_ai" => Ixway.Capabilities.Source.EpochAI,
    "swebench_verified" => Ixway.Capabilities.Source.SWEBenchVerified
  }

  @doc """
  The seven task classes.

  Six are kinds of work. `instruction_following` is the seventh and is
  cross-cutting: it is the property that decides whether a `code_edit` answer
  applies cleanly at all, not a competitor to the other six. It is stored as a
  class and consumed as a gate, which is why
  `Ixway.Gateway.Routing.Capability` refuses it as a `task_class` option.
  """
  @spec task_classes() :: [String.t()]
  def task_classes, do: @task_classes

  @doc "The six task classes a strategy may rank on."
  @spec work_classes() :: [String.t()]
  def work_classes, do: @task_classes -- ["instruction_following"]

  @doc "The complexity levels, including `unstratified` for a publisher that measured no level."
  @spec complexity_levels() :: [String.t()]
  def complexity_levels, do: @complexity_levels

  @doc "The provenance vocabulary."
  @spec provenances() :: [String.t()]
  def provenances, do: @provenances

  @doc "The confidence vocabulary, most confident first."
  @spec confidences() :: [String.t()]
  def confidences, do: @confidences

  @doc """
  The PubSub topic `Ixway.Capabilities.RefreshWorker` signals a reload on.

  Every node's `Ixway.Capabilities.Refresher` listens and warms its own
  table: the cron job runs on one node, and the table is per node.
  """
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "The seedable sources, by name."
  @spec adapters() :: %{String.t() => module()}
  def adapters, do: @adapters

  @doc """
  Loads `capability_current` into the request path's ETS table.

  Tolerant of a down database in the way `Ixway.Observe.Writer`'s chain warm
  is: the proxy must serve without a capability table, and a strategy reading
  an empty one falls back, which is the OSS default anyway. Returns `:ok` or
  `{:error, reason}` and raises nothing.
  """
  @spec warm() :: :ok | {:error, term()}
  def warm do
    Repo.all(Current)
    |> Enum.map(&entry/1)
    |> CapabilityScores.replace_all()
  rescue
    exception ->
      Logger.warning("capability score warm failed: #{Exception.message(exception)}")
      {:error, exception}
  end

  defp entry(row) do
    {{row.model_ref, row.task_class, row.complexity_level},
     %{
       score: row.score,
       confidence: confidence_atom(row.confidence),
       n_sources: row.n_sources,
       sample_n: row.min_sample_n,
       stratified: row.stratified,
       as_of: row.newest_observed_at
     }}
  end

  defp confidence_atom("high"), do: :high
  defp confidence_atom("medium"), do: :medium
  defp confidence_atom("low"), do: :low
  defp confidence_atom(_other), do: :unknown

  @doc """
  Recomputes percentiles, rebuilds the projection, and warms this node's ETS.

  The warm at the end is a convenience for a single-node deployment and for
  the suite. On a cluster it reaches only the node that ran it; every node
  picks the rebuild up when `Ixway.Capabilities.RefreshWorker` next signals,
  within the quarter-hour.
  """
  @spec rebuild() :: {:ok, map()}
  def rebuild do
    {:ok, counts} = Projection.rebuild()
    warm()
    {:ok, counts}
  end

  @doc """
  Ingests one source's published scores.

  `opts` are the adapter's: a `:file` or `:from` path, or `:fetch` to read the
  publisher over the network. Rows land regardless of whether the source is
  enabled — enabling is a separate decision an operator makes with `--enable`,
  and ingesting first means the summary can show them what they would be
  turning on.
  """
  @spec seed(source :: String.t(), opts :: keyword()) :: {:ok, map()} | {:error, term()}
  def seed(source, opts \\ []) do
    case Map.fetch(@adapters, source) do
      {:ok, adapter} ->
        {:ok, _source} = ensure_source(adapter.descriptor())
        adapter.ingest(opts)

      :error ->
        {:error, {:unknown_source, source, Map.keys(@adapters)}}
    end
  end

  @doc """
  Records an operator's own label-to-model mapping and rebuilds.

  `operator_mapped` outranks every automatic method and is never overwritten
  by a later seed.

  **Re-run the seed afterwards.** A label that resolved to nothing produced an
  alias row and no score rows, so the mapping has nothing to reach yet; the
  next ingest of the same file writes the rows under the mapped `model_ref`,
  and is idempotent. The rebuild here is what makes an *already-scored* label
  — one promoted from `proposed_fuzzy` — count immediately.
  """
  @spec alias(
          source :: String.t(),
          label :: String.t(),
          model_ref :: String.t(),
          resolved_by :: String.t() | nil
        ) :: {:ok, map()} | {:error, term()}
  def alias(source, label, model_ref, resolved_by \\ nil) do
    with {:ok, mapped} <- Aliases.map(source, label, model_ref, resolved_by),
         {:ok, rebuilt} <- rebuild() do
      {:ok, Map.put(rebuilt, :alias, mapped)}
    end
  end

  @doc """
  Proposed name matches waiting on an operator, by model ref: a publisher's
  label that differs from a served model id only by a date or its spelling.
  Nothing scores through one until it is confirmed.
  """
  @spec pending_matches(model_refs :: [String.t()]) :: %{
          String.t() => [%{source: String.t(), label: String.t()}]
        }
  def pending_matches(model_refs) when is_list(model_refs) do
    Repo.all(
      from a in ModelAlias,
        where: a.match_method == "proposed_fuzzy" and a.model_ref in ^model_refs,
        order_by: [a.source, a.source_model_label],
        select: {a.model_ref, %{source: a.source, label: a.source_model_label}}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc """
  Promotes a proposed match to the operator's own mapping and enqueues the
  source's re-fetch, which writes the label's scores (`alias/4` explains why
  a rebuild alone cannot). Refuses a label that is no longer a proposal for
  `model_ref`, so a confirmation staged against an older seed cannot map a
  label somewhere else.
  """
  @spec confirm_match(
          source :: String.t(),
          label :: String.t(),
          model_ref :: String.t(),
          resolved_by :: String.t() | nil
        ) :: {:ok, map()} | {:error, term()}
  def confirm_match(source, label, model_ref, resolved_by) do
    case Aliases.get(source, label) do
      %ModelAlias{match_method: "proposed_fuzzy", model_ref: ^model_ref} ->
        with {:ok, result} <- __MODULE__.alias(source, label, model_ref, resolved_by),
             {:ok, _job} <- SeedWorker.enqueue(source),
             do: {:ok, result}

      _moved ->
        {:error, :stale_revision}
    end
  end

  @doc """
  Queues a re-fetch of every enabled source, on an operator's request. Only
  then does the deployment contact a publisher: there is no schedule. A
  source already being fetched is not queued twice. Returns the names queued.
  """
  @spec refresh_enabled() :: {:ok, [String.t()]} | {:error, term()}
  def refresh_enabled do
    Enum.reduce_while(sources(), {:ok, []}, fn
      %Source{enabled: true, name: name}, {:ok, names} ->
        case SeedWorker.enqueue(name) do
          {:ok, _job} -> {:cont, {:ok, names ++ [name]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end

      _off, acc ->
        {:cont, acc}
    end)
  end

  @doc "Whether a source re-fetch is queued or running."
  @spec refreshing?() :: boolean()
  def refreshing? do
    Repo.exists?(
      from j in Oban.Job,
        where:
          j.worker == ^inspect(SeedWorker) and
            j.state in ["available", "scheduled", "executing", "retryable"]
    )
  end

  @doc """
  Every source row, name order — what `mix ixway.capabilities.seed` prints and
  the operator reads before enabling one.
  """
  @spec sources() :: [Source.t()]
  def sources, do: Repo.all(from s in Source, order_by: s.name)

  @doc "One source row, or nil."
  @spec source(name :: String.t()) :: Source.t() | nil
  def source(name), do: Repo.get(Source, name)

  @doc """
  Turns a source on or off, then rebuilds so the change is visible at once.

  Disabling removes the source's influence without deleting a row: its scores
  stay stored, keep superseding each other, and stop reaching the projection.
  """
  @spec enable_source(name :: String.t(), enabled :: boolean()) ::
          {:ok, Source.t()} | {:error, :unknown_source}
  def enable_source(name, enabled) when is_boolean(enabled) do
    case source(name) do
      nil ->
        {:error, :unknown_source}

      row ->
        {:ok, updated} =
          row
          |> Ecto.Changeset.change(enabled: enabled, updated_at: DateTime.utc_now())
          |> Repo.update()

        rebuild()
        {:ok, updated}
    end
  end

  @doc """
  Inserts a source descriptor if it is absent, leaving `enabled` alone.

  Re-runnable: a seed refreshes the licence and attribution text a publisher
  may have changed, and never re-disables a source the operator turned on.
  """
  @spec ensure_source(descriptor :: map()) :: {:ok, Source.t()}
  def ensure_source(descriptor) do
    now = DateTime.utc_now()

    entry =
      descriptor
      |> Map.take([
        :name,
        :display_name,
        :trust_weight,
        :default_provenance,
        :license,
        :terms_url,
        :attribution_text,
        :refresh_interval_s
      ])
      |> Map.merge(%{enabled: false, inserted_at: now, updated_at: now})

    Repo.insert_all(Source, [entry],
      conflict_target: [:name],
      on_conflict:
        {:replace,
         [
           :display_name,
           :trust_weight,
           :default_provenance,
           :license,
           :terms_url,
           :attribution_text,
           :updated_at
         ]}
    )

    {:ok, source(descriptor.name)}
  end

  @doc """
  Marks a source's sync outcome. Called by the adapters at the end of an ingest.
  """
  @spec record_sync(name :: String.t(), status :: String.t()) :: :ok
  def record_sync(name, status) do
    now = DateTime.utc_now()

    Repo.update_all(from(s in Source, where: s.name == ^name),
      set: [last_synced_at: now, last_sync_status: status, updated_at: now]
    )

    :ok
  end

  @doc """
  What class each model in the pool's percentiles would suggest — a proposal,
  never a declaration.

  The band is read off the trust-weighted `code_repair` and
  `agentic_tool_use` percentiles at `unstratified`, because those are the two
  classes Epoch fills for every model and because they are the closest
  published proxy for what a coding session actually does. `frontier` at
  `>= 0.8`, `standard` at `>= 0.4`, `light` below — and `nil` for a model the
  table cannot speak for at all, which is listed rather than filled in.

  Writes nothing, ever (ADR-0084 decision 8).
  """
  @proposal_classes ["code_repair", "agentic_tool_use"]

  @spec propose() :: [map()]
  def propose, do: ModelCatalog.models_by_backend() |> Map.keys() |> propose()

  @doc """
  The same proposal for the given model refs, such as models a provider
  listed before any backend serves them. A proposal, never a declaration.
  """
  @spec propose(model_refs :: [String.t()]) :: [map()]
  def propose(model_refs) when is_list(model_refs) do
    rows =
      Repo.all(
        from c in Current,
          where:
            c.complexity_level == "unstratified" and c.task_class in ^@proposal_classes and
              c.model_ref in ^model_refs
      )
      |> Enum.group_by(& &1.model_ref)

    cohorts = proposal_cohorts()

    model_refs
    |> Enum.sort()
    |> Enum.map(&proposal(&1, Map.get(rows, &1, []), Map.get(cohorts, &1)))
  end

  # `cohort_n` lives on the rows, not on the projection: the projection knows
  # how many *sources* agreed, and an operator reading a proposal wants to
  # know how many *models* the rank was taken over. The smallest cohort behind
  # the proposal is the honest number — a rank over six models is not the
  # claim a rank over sixty is (ADR-0084 decision 2).
  defp proposal_cohorts do
    Repo.all(
      from s in Score,
        where:
          is_nil(s.superseded_at) and not is_nil(s.cohort_n) and
            s.complexity_level == "unstratified" and s.task_class in ^@proposal_classes,
        group_by: s.model_ref,
        select: {s.model_ref, min(s.cohort_n)}
    )
    |> Map.new()
  end

  defp proposal(model_ref, [], _cohort_n) do
    %{
      model: model_ref,
      suggested_class: nil,
      score: nil,
      classes: [],
      sources: [],
      cohort_n: nil,
      confidence: nil
    }
  end

  defp proposal(model_ref, rows, cohort_n) do
    score = Enum.reduce(rows, 0.0, &(&2 + &1.score)) / length(rows)

    %{
      model: model_ref,
      suggested_class: band(score),
      score: score,
      classes: rows |> Enum.map(& &1.task_class) |> Enum.sort(),
      sources: rows |> Enum.flat_map(& &1.sources) |> Enum.uniq() |> Enum.sort(),
      cohort_n: cohort_n,
      confidence: rows |> Enum.map(& &1.confidence) |> Enum.max_by(&confidence_rank/1)
    }
  end

  # `@confidences` is best-first, so the index *is* the badness rank.
  defp confidence_rank(confidence) do
    Enum.find_index(@confidences, &(&1 == confidence)) || length(@confidences)
  end

  defp band(score) when score >= 0.8, do: :frontier
  defp band(score) when score >= 0.4, do: :standard
  defp band(_score), do: :light
end
