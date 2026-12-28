defmodule Ixway.Efficiency.Store do
  @moduledoc """
  Transactional finding import. Sources propose; the host recomputes every
  deterministic candidate from detection's own snapshot. No supplied prose,
  authority, reviewer fields or savings assertion crosses this v1 boundary.

  Project advisory locks serialize imports across nodes. The independent unique
  occurrence constraint makes retries idempotent. Surviving occurrence overlap
  reconnects a finding when retention removes an original carrier anchor.
  """
  import Ecto.Query

  alias Ixway.Efficiency.{
    Assessment,
    Catalog,
    Detection,
    Finding,
    Issues,
    Method,
    Occurrence,
    Run
  }

  alias Ixway.Observe.Blocks.Store, as: BlockStore
  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo

  @doc "Recomputes candidate evidence and imports validated findings in a transaction. `requester_id` records who asked for a manual scan; it grants nothing."
  @spec persist(
          snapshot :: map(),
          candidates :: [map()],
          source :: String.t(),
          requester_id :: String.t() | nil
        ) :: {:ok, map()} | {:error, atom()}
  def persist(snapshot, candidates, source, requester_id \\ nil) do
    method = Method.for_config(snapshot.config)
    canonical = method.candidates(snapshot, snapshot.config)

    with true <- valid?(candidates, canonical),
         true <- occurrences_valid?(method, candidates),
         true <- Repo.in_transaction?() do
      # These references do not keep content alive; the shared storage lock
      # prevents a collector from racing validation and the reference insert.
      Repo.query!("SELECT pg_advisory_xact_lock_shared($1)", [
        BlockStore.references_lock()
      ])

      if current_evidence?(method, snapshot, candidates) do
        Catalog.persist!()
        run = run!(requester_id, snapshot, source)
        findings = Enum.map(candidates, &candidate!(method, &1, run))

        {:ok,
         %{run_id: run.id, finding_ids: Enum.map(findings, & &1.id), coverage: snapshot.coverage}}
      else
        {:error, :stale_evidence}
      end
    else
      _ -> {:error, :invalid_candidates}
    end
  end

  defp current_evidence?(method, snapshot, candidates) do
    Detection.active?(snapshot.project_id) and
      method.current_evidence?(named_requests(snapshot.project_id, candidates), candidates)
  end

  # The recheck runs under the authority lock. It settles which of the requests
  # the candidates name are still analyzable once, before the detector's joins,
  # and never reads the project's whole history.
  defp named_requests(project_id, candidates) do
    ids = for c <- candidates, o <- c.occurrences, uniq: true, do: o.request_id
    named = project_id |> Detection.requests() |> where([request: r], r.id in ^ids)

    from(r in {"named_requests", RequestRecord}, as: :request)
    |> with_cte("named_requests", as: ^named, materialized: true)
  end

  defp valid?(candidates, canonical) when is_list(candidates) do
    length(candidates) <= length(canonical) and Enum.uniq(candidates) == candidates and
      Enum.all?(candidates, &(&1 in canonical))
  end

  defp valid?(_, _), do: false

  defp occurrences_valid?(method, candidates),
    do: Enum.all?(candidates, &(validate_occurrences(method, &1.occurrences) == :ok))

  defp run!(requester_id, snapshot, source) do
    Repo.insert!(%Run{
      project_id: snapshot.project_id,
      source: source,
      method_version: snapshot.method_version,
      config_revision: snapshot.config_revision,
      config: snapshot.config,
      coverage: snapshot.coverage,
      window_start: snapshot.window_start,
      window_end: snapshot.window_end,
      actor_id: requester_id,
      snapshot_hash: digest(snapshot)
    })
  end

  @doc false
  @spec candidate!(module(), map(), Run.t()) :: Finding.t()
  def candidate!(method, candidate, run) do
    times = Enum.map(candidate.occurrences, & &1.requested_at)
    first = Enum.min(times, DateTime)
    last = Enum.max(times, DateTime)

    finding =
      existing(method, candidate) ||
        Repo.insert!(%Finding{
          project_id: candidate.project_id,
          virtual_key_id: candidate.virtual_key_id,
          type_id: candidate.type_id,
          type_version: candidate.type_version,
          grouping_version: method.grouping_version(),
          group_key: candidate.group_key,
          source: run.source,
          first_seen_at: first,
          last_seen_at: last,
          review_state: "open",
          review_revision: 0,
          verification_state: "not_started"
        })

    :ok = upsert_occurrences(method, finding, candidate.occurrences)

    finding =
      finding
      |> Ecto.Changeset.change(
        first_seen_at: Enum.min([first, finding.first_seen_at], DateTime),
        last_seen_at: Enum.max([last, finding.last_seen_at], DateTime)
      )
      |> Repo.update!()

    evidence =
      Map.merge(method.assessment_evidence(candidate), %{
        "provenance" => candidate.provenance,
        "metrics" => candidate.metrics,
        "coverage" => run.coverage,
        "window_start" => DateTime.to_iso8601(run.window_start),
        "window_end" => DateTime.to_iso8601(run.window_end)
      })

    hash = digest([run.method_version, run.config_revision, evidence])

    exists =
      Repo.exists?(
        from a in Assessment,
          where:
            a.finding_id == ^finding.id and a.source == ^run.source and a.snapshot_hash == ^hash
      )

    unless exists do
      revision =
        Repo.one(
          from a in Assessment,
            where: a.finding_id == ^finding.id,
            select: coalesce(max(a.revision), 0)
        ) + 1

      Repo.insert!(%Assessment{
        finding_id: finding.id,
        run_id: run.id,
        revision: revision,
        source: run.source,
        snapshot_hash: hash,
        evidence: evidence
      })
    end

    Issues.attach!(finding)
  end

  defp existing(method, candidate) do
    direct =
      Repo.one(
        from f in Finding,
          where:
            f.project_id == ^candidate.project_id and
              f.virtual_key_id == ^candidate.virtual_key_id,
          where: f.type_id == ^candidate.type_id and f.group_key == ^candidate.group_key,
          lock: "FOR UPDATE"
      )

    direct || overlap(method, candidate)
  end

  defp overlap(method, candidate) do
    case Method.occurrence_kind(method) do
      :input_position -> overlap_positions(candidate)
      :request -> overlap_requests(candidate)
    end
  end

  defp overlap_positions(candidate) do
    footprint =
      Enum.map(candidate.occurrences, fn o ->
        %{"request_id" => o.request_id, "position" => o.position, "hash" => o.block_hash}
      end)

    Repo.one(
      from f in Finding,
        join: o in Occurrence,
        on: o.finding_id == f.id,
        where:
          f.project_id == ^candidate.project_id and f.virtual_key_id == ^candidate.virtual_key_id,
        where: f.type_id == ^candidate.type_id,
        where: o.kind == "input_position",
        where:
          fragment(
            "EXISTS (SELECT 1 FROM jsonb_to_recordset(?::jsonb) AS fp(request_id text, position integer, hash text) WHERE fp.request_id::uuid = ? AND fp.position = ? AND fp.hash = encode(?, 'hex'))",
            ^footprint,
            o.request_id,
            o.position,
            o.block_hash
          ),
        order_by: [asc: f.inserted_at, asc: f.id],
        limit: 1,
        select: f
    )
  end

  defp overlap_requests(candidate) do
    footprint =
      Enum.map(candidate.occurrences, fn o ->
        %{"request_id" => o.request_id, "cause" => Map.get(o, :cause, "")}
      end)

    Repo.one(
      from f in Finding,
        join: o in Occurrence,
        on: o.finding_id == f.id,
        where:
          f.project_id == ^candidate.project_id and f.virtual_key_id == ^candidate.virtual_key_id,
        where: f.type_id == ^candidate.type_id,
        where: o.kind == "request",
        where:
          fragment(
            "EXISTS (SELECT 1 FROM jsonb_to_recordset(?::jsonb) AS fp(request_id text, cause text) WHERE fp.request_id::uuid = ? AND fp.cause = ?)",
            ^footprint,
            o.request_id,
            o.discriminator
          ),
        order_by: [asc: f.inserted_at, asc: f.id],
        limit: 1,
        select: f
    )
  end

  @doc """
  Whether every occurrence of a candidate fits the method's occurrence kind. A
  request-kind occurrence must name a cause code from the method's fixed
  vocabulary; an unknown code is rejected before anything is written.
  """
  @spec validate_occurrences(method :: module(), occurrences :: [map()]) ::
          :ok | {:error, :unknown_cause_code}
  def validate_occurrences(method, occurrences) do
    case Method.occurrence_kind(method) do
      :input_position ->
        :ok

      :request ->
        codes = Method.cause_codes(method)

        if Enum.all?(occurrences, &(Map.get(&1, :cause, "") in codes)),
          do: :ok,
          else: {:error, :unknown_cause_code}
    end
  end

  @position_replace [:stored_bytes, :local_tokens, :tokenizer, :updated_at]
  @request_replace [
    :requested_at,
    :predecessor_request_id,
    :stored_bytes,
    :cold_tokens,
    :cache_write_tokens,
    :cache_read_tokens,
    :cost_usd,
    :cost_unpriced,
    :updated_at
  ]

  @doc """
  Idempotently write a candidate's occurrences. The identity is
  `(finding, request, kind, discriminator)`; a conflict refreshes measurements
  and evidence (including the predecessor request) and never adds a row.
  """
  @spec upsert_occurrences(method :: module(), finding :: Finding.t(), occurrences :: [map()]) ::
          :ok | {:error, :unknown_cause_code}
  def upsert_occurrences(method, finding, occurrences) do
    with :ok <- validate_occurrences(method, occurrences) do
      now = DateTime.utc_now()

      case Method.occurrence_kind(method) do
        :input_position ->
          insert_occurrences(
            Enum.map(occurrences, &position_row(finding, &1, now)),
            @position_replace
          )

        :request ->
          occurrences
          |> Enum.uniq_by(&{&1.request_id, Map.get(&1, :cause, "")})
          |> Enum.map(&request_row(finding, &1, now))
          |> insert_occurrences(@request_replace)
      end
    end
  end

  defp insert_occurrences(rows, replace) do
    Repo.insert_all(Occurrence, rows,
      on_conflict: {:replace, replace},
      conflict_target: [:finding_id, :request_id, :kind, :discriminator]
    )

    :ok
  end

  defp position_row(finding, occurrence, now) do
    block_hash = Base.decode16!(occurrence.block_hash, case: :mixed)

    %{
      id: Ecto.UUID.generate(),
      finding_id: finding.id,
      request_id: occurrence.request_id,
      kind: "input_position",
      discriminator: Occurrence.position_discriminator(occurrence.position, block_hash),
      position: occurrence.position,
      block_hash: block_hash,
      requested_at: occurrence.requested_at,
      stored_bytes: occurrence.stored_bytes,
      local_tokens: occurrence.local_tokens,
      tokenizer: occurrence.tokenizer,
      inserted_at: now,
      updated_at: now
    }
  end

  defp request_row(finding, occurrence, now) do
    %{
      id: Ecto.UUID.generate(),
      finding_id: finding.id,
      request_id: occurrence.request_id,
      kind: "request",
      discriminator: Map.get(occurrence, :cause, ""),
      position: nil,
      block_hash: nil,
      predecessor_request_id: Map.get(occurrence, :predecessor_request_id),
      requested_at: occurrence.requested_at,
      stored_bytes: Map.get(occurrence, :stored_bytes),
      local_tokens: Map.get(occurrence, :local_tokens),
      tokenizer: Map.get(occurrence, :tokenizer),
      cold_tokens: Map.get(occurrence, :cold_tokens),
      cache_write_tokens: Map.get(occurrence, :cache_write_tokens),
      cache_read_tokens: Map.get(occurrence, :cache_read_tokens),
      cost_usd: Map.get(occurrence, :cost_usd),
      cost_unpriced: Map.get(occurrence, :cost_unpriced, false),
      inserted_at: now,
      updated_at: now
    }
  end

  @doc "Canonical deterministic snapshot identity, independent of map iteration order."
  @spec digest(value :: term()) :: String.t()
  def digest(value),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(canonical(value)))
      |> Base.encode16(case: :lower)

  defp canonical(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp canonical(%_{} = struct), do: struct |> Map.from_struct() |> canonical()

  defp canonical(map) when is_map(map),
    do: map |> Enum.map(fn {k, v} -> {k, canonical(v)} end) |> Enum.sort()

  defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)
  defp canonical(value), do: value
end
