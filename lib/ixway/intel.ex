defmodule Ixway.Intel do
  @moduledoc """
  Local intelligence: fingerprint derivation over turns, the
  serving subtree, and the coverage invariants.

  Configuration follows `Ixway.Observe.Extract`'s discipline exactly — the
  feature runs on a complete opt-in and resolves `:off` otherwise, with a
  bare module atom accepted as the embedder (the test seam). Scheduling
  follows traffic (ADR-0039): accretion calls `schedule_turns/1` inside its
  transaction, debounced onto the `:intel` queue, and `mix ixway.intel` is
  the repair path over history, never the trigger.

  Nothing here runs on the request path. The static half of that claim is
  `.reach.exs` (request-path modules may not call `Nx.Serving`, `Bumblebee`,
  or `Ixway.Intel*`); the dynamic half is `IntelIronRuleTest`.
  """

  import Ecto.Query

  alias Ixway.Intel.{Contribution, Fingerprint, FingerprintedTurn, Generation, TurnFingerprint}
  alias Ixway.Intel.Worker
  alias Ixway.Observe.Extract.{Digest, Eligibility}
  alias Ixway.Operator.Settings
  alias Ixway.Repo

  @default_bits 256
  @default_epsilon 2.0
  @default_projection_seed 84_202_608
  @default_sequence_length 512
  @default_turn_idle_ms 120_000

  @doc "Raw feature config; empty when nothing is configured."
  @spec config() :: keyword()
  def config do
    (Application.get_env(:ixway, __MODULE__) || [])
    |> Keyword.put(:embedder, normalize_embedder(Settings.value!("intel.embedder")))
    |> Keyword.put(:model_repo, Settings.value!("intel.model_repo"))
    |> Keyword.put(:model_revision, Settings.value!("intel.model_revision"))
    |> Keyword.put(:cache_dir, Settings.value!("intel.cache_dir"))
    |> Keyword.put(:offline, Settings.value!("intel.offline"))
    |> Keyword.put(:serve, Settings.value!("intel.serve"))
    |> Keyword.put(:bits, Settings.value!("intel.bits"))
    |> Keyword.put(:epsilon, Settings.value!("intel.epsilon"))
    |> Keyword.put(:projection_seed, Settings.value!("intel.projection_seed"))
    |> Keyword.put(:sequence_length, Settings.value!("intel.sequence_length"))
    |> Keyword.put(:batch_size, Settings.value!("intel.batch_size"))
    |> Keyword.put(:batch_timeout, Settings.value!("intel.batch_timeout_ms"))
    |> Keyword.put(:params_filename, Settings.value!("intel.params_filename"))
  end

  @doc """
  Resolves the embedder: `:off`, or a module implementing
  `Ixway.Intel.Embedder`. `:serving` requires the model repo *and* pinned
  revision — a half-configured embedder resolves `:off`, silently, exactly
  as a half-configured extract backend does.
  """
  @spec embedder() :: :off | module()
  def embedder do
    case Keyword.get(config(), :embedder) do
      nil ->
        :off

      :off ->
        :off

      :serving ->
        if config()[:model_repo] && config()[:model_revision] do
          Ixway.Intel.Embedder.Serving
        else
          :off
        end

      module when is_atom(module) ->
        module
    end
  end

  @doc "Whether fingerprint derivation is on for this node."
  @spec configured?() :: boolean()
  def configured?, do: embedder() != :off

  @doc "Whether this node hosts the serving (vs. reaching a peer's over `:pg`)."
  @spec serve?() :: boolean()
  def serve?, do: Keyword.get(config(), :serve, true)

  @doc """
  The pipeline parameters — one source for both derivation and identity.

  `sequence_length` is here rather than only in `Ixway.Intel.Serving`
  because it is an *input to the embedding*: the tokenizer truncates to it,
  so two nodes configured differently produce different vectors for the same
  long turn. ADR-0023 makes anything with that property part of the
  fingerprint's identity, so it renders into the pipeline version and the
  serving reads it from here.
  """
  @spec params() :: %{
          bits: pos_integer(),
          epsilon: float(),
          seed: integer(),
          sequence_length: pos_integer()
        }
  def params do
    %{
      bits: Keyword.get(config(), :bits, @default_bits),
      epsilon: Keyword.get(config(), :epsilon, @default_epsilon),
      seed: Keyword.get(config(), :projection_seed, @default_projection_seed),
      sequence_length: sequence_length()
    }
  end

  @doc "The tokenizer's truncation length — an embedding input, hence identity."
  @spec sequence_length() :: pos_integer()
  def sequence_length,
    do: Keyword.get(config(), :sequence_length, @default_sequence_length)

  @doc "The current generation triple, or `:off` when no embedder is configured."
  @spec generation() :: Generation.t() | :off
  def generation do
    case embedder() do
      :off -> :off
      module -> Generation.new(module, params())
    end
  end

  @doc """
  The serving subtree for this node: empty unless the `:serving` embedder is
  configured and this node opted to serve. Started *after* the endpoint in
  the application's supervision tree — the proxy never waits on a weight
  fetch, and every intel consumer snoozes while the serving is absent.
  """
  @spec children() :: [Supervisor.child_spec() | {module(), term()} | module()]
  def children do
    [
      {Task.Supervisor, name: Ixway.Intel.TaskSupervisor},
      {DynamicSupervisor, name: Ixway.Intel.ServingSupervisor, strategy: :one_for_one},
      Ixway.Intel.ServingKeeper
    ]
  end

  @doc """
  Debounced scheduling from accretion (ADR-0039's shape, same trigger as
  labeling): each touched turn gets a job at `now + turn_idle_ms`, and every
  further request pushes it out, so a twenty-request turn embeds once.
  Returns the number of turns scheduled; zero — enqueuing nothing — when no
  embedder is configured on this node.
  """
  @spec schedule_turns(turn_ids :: [Ecto.UUID.t()]) :: non_neg_integer()
  def schedule_turns([]), do: 0

  def schedule_turns(turn_ids) do
    if configured?() do
      turn_ids = Enum.uniq(turn_ids)
      Enum.each(turn_ids, &insert_scheduled/1)
      length(turn_ids)
    else
      0
    end
  end

  # `:replace` is a `Worker.new/2` option — a virtual field of the job
  # changeset. Passed to `Oban.insert!/2` instead it is silently ignored and
  # the debounce never pushes out, which is how the extract tier shipped it
  # and what `IxwayTest`'s reschedule case now catches at both grains.
  defp insert_scheduled(turn_id) do
    %{"turn_id" => turn_id}
    |> Worker.new(schedule_in: div(turn_idle_ms(), 1000), replace: [scheduled: [:scheduled_at]])
    |> Oban.insert!()
  end

  @doc "How long a turn must be quiet before it is fingerprinted."
  @spec turn_idle_ms() :: pos_integer()
  def turn_idle_ms do
    case Settings.resolve("intel.turn_idle_ms") do
      {:ok, %{source: source, value: value}} when source in [:environment, :store] -> value
      _default -> Keyword.get(config(), :turn_idle_ms) || @default_turn_idle_ms
    end
  end

  defp normalize_embedder("off"), do: :off
  defp normalize_embedder("serving"), do: :serving
  defp normalize_embedder(value), do: value

  @doc """
  Fingerprints one turn: memo hit anchors at zero model calls, a miss runs
  the pipeline, persists, anchors, and offers the packed fingerprint to the
  contribution seam. Returns `{:ok, :memo | :derived}` or the error the
  worker maps to its retry discipline.
  """
  @spec fingerprint_turn(turn_id :: Ecto.UUID.t(), embedder :: module()) ::
          {:ok, :memo | :derived} | {:error, term()}
  def fingerprint_turn(turn_id, embedder) do
    generation = Generation.new(embedder, params())

    with {:ok, messages} <- Digest.load_turn(turn_id) do
      digest = Digest.build(messages)
      digest_hash = Digest.hash(digest)

      case lookup(digest_hash, generation) do
        %TurnFingerprint{} = row ->
          anchor(turn_id, row.id)
          {:ok, :memo}

        nil ->
          derive_and_persist(turn_id, digest, digest_hash, embedder, generation)
      end
    end
  end

  defp lookup(digest_hash, generation) do
    Repo.get_by(TurnFingerprint,
      digest_hash: digest_hash,
      model_id: generation.model_id,
      model_revision: generation.model_revision,
      pipeline_version: generation.pipeline_version
    )
  end

  defp derive_and_persist(turn_id, digest, digest_hash, embedder, generation) do
    with {:ok, result} <- Fingerprint.derive(digest, embedder, Map.to_list(params())) do
      %TurnFingerprint{}
      |> TurnFingerprint.changeset(%{
        digest_hash: digest_hash,
        model_id: generation.model_id,
        model_revision: generation.model_revision,
        pipeline_version: generation.pipeline_version,
        dims: result.dims,
        embedding: Nx.to_binary(result.embedding),
        bits: result.bits,
        epsilon: result.epsilon,
        fingerprint: result.fingerprint
      })
      |> Repo.insert!(
        on_conflict: :nothing,
        conflict_target: [:digest_hash, :model_id, :model_revision, :pipeline_version]
      )

      # Re-read rather than trust the returned struct. `binary_id` primary
      # keys are generated client-side, so a struct that lost the `:nothing`
      # conflict comes back carrying an id no row has — anchoring to it would
      # point at nothing. The read is one indexed lookup, off the request
      # path, and it is the only value that is true in both outcomes.
      row = lookup(digest_hash, generation)

      anchor(turn_id, row.id)
      Contribution.offer(row)

      :telemetry.execute([:ixway, :intel, :fingerprinted], %{count: 1}, %{})

      {:ok, :derived}
    end
  end

  # Additive, and per generation: a turn gains this generation's anchor and
  # keeps any it holds in another (ADR-0023 — generations coexist, ADR-0033 —
  # anchoring repairs a dead anchor and never moves a live one).
  defp anchor(turn_id, turn_fingerprint_id) do
    Repo.insert!(
      %FingerprintedTurn{turn_id: turn_id, turn_fingerprint_id: turn_fingerprint_id},
      on_conflict: :nothing,
      conflict_target: [:turn_id, :turn_fingerprint_id]
    )
  end

  @doc """
  ADR-0015-style coverage finding: eligible turns no fingerprint anchor and
  no `:intel` job explains — ADR-0039's lesson ("there is no invariant for
  'eligible turn that was never offered to a model'"), built in from the
  start this time.

  Any incomplete job excuses the gap, future-scheduled included — a
  deliberate divergence from the session audit's due-jobs-only rule
  (ADR-0041): sessions are only scanned once *settled*, past the window a
  debounce lives in, while turns have no settled predicate, so a turn's
  future-scheduled job is precisely its pending path to coverage. What this
  finding hunts is the turn with *nothing* — never scheduled at all. Reports
  nothing when intel is off on this node: off is configuration, not a gap.
  """
  @spec coverage_findings(limit :: pos_integer()) :: [String.t()]
  def coverage_findings(limit \\ 5) do
    if configured?() do
      queued = incomplete_turn_ids()

      case Enum.reject(unfingerprinted_turn_ids(), &MapSet.member?(queued, &1)) do
        [] ->
          []

        missing ->
          sample = missing |> Enum.take(limit) |> Enum.join(", ")

          [
            "#{length(missing)} eligible turn(s) have no fingerprint anchor and no " <>
              "intel job — e.g. #{sample}"
          ]
      end
    else
      []
    end
  end

  @doc """
  Eligible turns carrying no fingerprint anchor **in the given generation** —
  what the backfill enqueues and what the coverage invariant counts, from one
  definition so the two can never disagree.

  Generation-scoped for the reason ADR-0023 gives: a model change is an
  append, so turns already fingerprinted under the *old* generation are
  uncovered under the new one and must be re-offered. Asking only "does this
  turn have any anchor at all" would make a model upgrade a silent no-op —
  the backfill enqueuing nothing and the audit reporting full coverage while
  the new generation's corpus stayed empty.
  """
  @spec unfingerprinted_turn_ids(generation :: Generation.t() | :off) :: [Ecto.UUID.t()]
  def unfingerprinted_turn_ids(generation \\ generation())

  def unfingerprinted_turn_ids(:off), do: []

  def unfingerprinted_turn_ids(%Generation{} = generation) do
    covered =
      from a in FingerprintedTurn,
        join: f in TurnFingerprint,
        on: f.id == a.turn_fingerprint_id,
        where: f.model_id == ^generation.model_id,
        where: f.model_revision == ^generation.model_revision,
        where: f.pipeline_version == ^generation.pipeline_version,
        select: a.turn_id

    Repo.all(
      from t in subquery(Eligibility.eligible_turns_query()),
        where: t.id not in subquery(covered),
        select: t.id
    )
  end

  defp incomplete_turn_ids do
    Repo.all(
      from j in Oban.Job,
        where: j.worker == "Ixway.Intel.Worker",
        where: j.state in ["available", "scheduled", "executing", "retryable"],
        select: j.args["turn_id"]
    )
    |> MapSet.new()
  end
end
