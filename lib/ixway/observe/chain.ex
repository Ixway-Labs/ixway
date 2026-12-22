defmodule Ixway.Observe.Chain do
  @moduledoc """
  The tamper-evident ledger chain: its canonical row serialization, and the
  auditor that checks it.

  Every settled row carries `chain_seq` (monotonic within `chain_id`, which is
  the writing node's name), `row_hash` over the row's billing-relevant fields,
  and `prev_row_hash` linking to its predecessor. Together those make the three
  edits worth detecting observable: mutating a row breaks its own hash,
  removing or reordering rows breaks the back-links, and inserting one breaks
  sequence contiguity.

  **The serialization lives here rather than in `Ixway.Observe.Buffer` because
  the writer and the auditor must not be able to drift.** A verifier carrying
  its own copy of the encoding agrees with a corrupted writer and disagrees
  with a correct one, which is worse than having no verifier at all.

  What this does *not* prove: an attacker who can write to the database can
  also recompute the whole chain forward from the row they altered. The chain
  makes tampering **evident to anyone holding an earlier hash** — it is not by
  itself a defense against a writer. Anchoring hashes off-box is what closes
  that, and is out of scope here.

  ## Retention anchors

  `Ixway.Observe.Retention.prune_ledger/2` deletes a chain's oldest rows as a
  contiguous seq prefix, recording the last pruned row's `(seq, row_hash)` in
  `chain_anchors` *before* deleting. The audit honors that record: a first
  retained row whose `prev_row_hash` matches the anchor and whose seq is
  `anchor_seq + 1` verifies, and the anchor's hash is checked rather than
  skipped — pruning must not weaken the left edge it creates. Everything the
  anchor does not vouch for still fails loudly: a first row past
  `anchor_seq + 1`, or an un-anchored chain that no longer starts at seq 1,
  is deletion-shaped and reported as exactly that.
  """

  import Ecto.Query

  alias Ixway.Repo

  @typedoc "A finding against one chain. `seq` is the row the audit stopped at."
  @type finding :: %{
          chain_id: String.t(),
          seq: integer(),
          kind: :hash_mismatch | :broken_link | :sequence_gap | :unknown_hash_version,
          detail: String.t()
        }

  @typedoc """
  Per-chain coverage, so a report cannot look clean by auditing nothing.
  `anchor_seq` is non-nil for a chain whose prefix retention has pruned —
  everything at or below it is deliberately absent, vouched for by the anchor.
  """
  @type chain_summary :: %{
          chain_id: String.t(),
          rows: non_neg_integer(),
          from: integer() | nil,
          to: integer() | nil,
          anchor_seq: integer() | nil
        }

  @type report :: %{
          ok?: boolean(),
          rows: non_neg_integer(),
          chains: [chain_summary()],
          findings: [finding()],
          unverifiable: [finding()]
        }

  # The encoding new rows are written under. Bumping this is a wire-format
  # change: add a `row_hash/2` clause for the new version and leave the old
  # clause in place forever, or every row written before the bump becomes
  # unverifiable.
  @current_hash_version 5

  # Not an encoding — the absence of one. Marks a row written before the
  # encoding was versioned, whose hash this build cannot reproduce and must
  # not accuse.
  @unverifiable_version 0

  # Every version with a `row_hash/2` clause. Old versions stay listed and
  # implemented after a bump — that is the entire point of the column.
  @known_hash_versions [1, 2, 3, 4, 5]

  @doc "The encoding version new rows are written under."
  @spec current_hash_version() :: pos_integer()
  def current_hash_version, do: @current_hash_version

  @doc "Stamp a prepared row with the next position in the selected ledger chain."
  @spec stamp(
          fields :: map(),
          chain :: %{chain_id: String.t(), seq: non_neg_integer(), prev_hash: binary() | nil}
        ) ::
          map()
  def stamp(fields, chain) do
    row =
      Map.merge(fields, %{
        chain_id: chain.chain_id,
        chain_seq: chain.seq + 1,
        prev_row_hash: chain.prev_hash,
        hash_version: current_hash_version(),
        inserted_at: DateTime.utc_now()
      })

    Map.put(row, :row_hash, row_hash(row))
  end

  @doc "Hashes a row under the current encoding."
  @spec row_hash(row :: map()) :: binary()
  def row_hash(row), do: row_hash(row, @current_hash_version)

  @doc """
  Hashes a row under a specific encoding version.

  Rows record the version they were written under, so that changing the
  serialization does not turn every historical row into a false accusation —
  which is what collapses the one distinction a tamper-evident ledger exists
  to make.

  **Version 1.** Fields are length-prefixed rather than delimiter-joined: a
  joined encoding lets two rows whose field boundaries shift produce identical
  bytes, which is precisely the forgery a tamper-evident chain must exclude.
  Independent of map ordering.

  **Version 2** covers the billing *inputs*, not only the outputs. Version 1
  hashed `cost_usd`, `baseline_cost_usd` and `saving_usd` — the conclusions —
  while leaving `usage`, the whole `counterfactual` map (its
  `methodology_version`, its price-row ids, its line items), `unpriced`,
  `cost_basis` and `virtual_key_id` unprotected. Every one of those could be
  edited with the audit still reporting a clean chain, which inverts the
  point: the tamper-evident ledger records the inputs precisely so a methodology
  correction can **re-derive** history, and an unprotected input means the
  re-derivation can be steered.

  The encoding version is itself the first hashed field, so a row cannot be
  re-labelled from one version to another and still verify under either.

  Version 1 rows stay verifiable under version 1 forever — that is what the
  version column is for, and re-hashing them under 2 would turn the entire
  existing ledger into a false accusation.

  **Version 3** adds the project, bounded application assertions, W3C trace
  identity, and capture provenance introduced by ADR-0051. Those fields decide
  which application execution and isolation boundary receives a billable row;
  leaving them outside the chain would let a database edit move spend between
  applications while the audit still reported clean. Version 1 and 2 remain
  byte-for-byte verifiable under their original encodings.

  **Version 4** binds optimization economics and the economic-admission
  verdict. These fields can change a savings claim or explain why no provider
  spend occurred, so leaving them outside the chain would make the new
  optimization ledger weaker than the billing ledger it extends.

  **Version 5** binds what the provider reported serving (ADR-0295):
  `served_model`, `served_source`, `served_config_fingerprint`,
  `served_service_tier` and `served_response_id`. Settlement writes them
  once, from the provider's own bytes, and a bill of materials states them
  as facts; an unprotected one could be edited to say a different model
  answered. Nothing updates these fields on a row written under version 5
  or later: the capture backfill touches only earlier rows, whose hashes do
  not cover them. `upstream_request_id` stays outside the chain, because a
  response header cannot prove the provider minted it (some servers echo
  the client's own `x-request-id`). So does `provider_conversation_id`
  (OpenAI Responses `conversation.id`): it labels the provider-side thread a
  response joined, not what served it, and the capture backfill may fill it.

  An older build reads a version 5 row as unverifiable, not divergent:
  `row_finding/2` checks the version before recomputing.
  """
  @spec row_hash(row :: map(), version :: pos_integer()) :: binary()
  def row_hash(row, 5), do: hash_fields(v5_fields(row))
  def row_hash(row, 4), do: hash_fields(v4_fields(row))
  def row_hash(row, 3), do: hash_fields(v3_fields(row))

  def row_hash(row, 2) do
    canonical =
      Enum.map(
        [
          "v2",
          row.chain_id,
          Integer.to_string(row.chain_seq),
          Base.encode16(row.prev_row_hash || <<>>),
          Base.encode16(row.idempotency_key),
          encode_id(row[:virtual_key_id]),
          row.requested_model || "",
          row.resolved_model || "",
          row.backend_id || "",
          row.status,
          DateTime.to_iso8601(row.requested_at),
          decimal_string(row.cost_usd),
          decimal_string(row.baseline_cost_usd),
          decimal_string(row.saving_usd),
          row.policy_source,
          # The recorded inputs, now also protected.
          boolean_string(row[:unpriced]),
          boolean_string(row[:baseline_unpriced]),
          row[:cost_basis] || "",
          stable_json(row[:usage]),
          stable_json(row[:counterfactual])
        ],
        fn field -> [Integer.to_string(byte_size(field)), ":", field] end
      )

    :crypto.hash(:sha256, canonical)
  end

  def row_hash(row, 1) do
    canonical =
      Enum.map(
        [
          row.chain_id,
          Integer.to_string(row.chain_seq),
          Base.encode16(row.prev_row_hash || <<>>),
          Base.encode16(row.idempotency_key),
          row.requested_model || "",
          row.resolved_model || "",
          row.backend_id || "",
          row.status,
          DateTime.to_iso8601(row.requested_at),
          decimal_string(row.cost_usd),
          decimal_string(row.baseline_cost_usd),
          decimal_string(row.saving_usd),
          row.policy_source
        ],
        fn field -> [Integer.to_string(byte_size(field)), ":", field] end
      )

    :crypto.hash(:sha256, canonical)
  end

  defp v3_fields(row) do
    [
      "v3",
      row.chain_id,
      Integer.to_string(row.chain_seq),
      encode_previous_hash(row.prev_row_hash),
      Base.encode16(row.idempotency_key),
      encode_id(row[:virtual_key_id]),
      encode_id(row[:project_id]),
      nil_string(row[:application_name]),
      nil_string(row[:environment]),
      nil_string(row[:release]),
      nil_string(row[:workflow_name]),
      nil_string(row[:workflow_version]),
      nil_string(row[:conversation_id]),
      encode_binary(row[:trace_id]),
      encode_binary(row[:caller_span_id]),
      integer_string(row[:trace_flags]),
      encode_binary(row[:tracestate_hash]),
      stable_json(row[:capture_provenance]),
      nil_string(row.requested_model),
      nil_string(row.resolved_model),
      nil_string(row.backend_id),
      row.status,
      DateTime.to_iso8601(row.requested_at),
      decimal_string(row.cost_usd),
      decimal_string(row.baseline_cost_usd),
      decimal_string(row.saving_usd),
      row.policy_source,
      boolean_string(row[:unpriced]),
      boolean_string(row[:baseline_unpriced]),
      nil_string(row[:cost_basis]),
      stable_json(row[:usage]),
      stable_json(row[:counterfactual])
    ]
  end

  defp v4_fields(row) do
    ["v4" | tl(v3_fields(row))] ++
      [
        integer_string(row[:optimization_cost_micro]),
        integer_string(row[:semantic_cache_net_saving_micro]),
        stable_json(row[:economic_admission])
      ]
  end

  defp v5_fields(row) do
    ["v5" | tl(v4_fields(row))] ++
      [
        nil_string(row[:served_model]),
        nil_string(row[:served_source]),
        nil_string(row[:served_config_fingerprint]),
        nil_string(row[:served_service_tier]),
        nil_string(row[:served_response_id])
      ]
  end

  defp hash_fields(fields) do
    canonical =
      Enum.map(fields, fn field -> [Integer.to_string(byte_size(field)), ":", field] end)

    :crypto.hash(:sha256, canonical)
  end

  defp encode_previous_hash(nil), do: Base.encode16(<<>>)
  defp encode_previous_hash(hash), do: Base.encode16(hash)

  defp nil_string(nil), do: ""
  defp nil_string(value), do: value

  defp decimal_string(nil), do: ""
  defp decimal_string(%Decimal{} = d), do: Decimal.to_string(d, :normal)

  defp boolean_string(true), do: "t"
  defp boolean_string(false), do: "f"
  defp boolean_string(nil), do: ""

  defp encode_id(nil), do: ""
  defp encode_id(<<_::binary-size(16)>> = raw), do: Base.encode16(raw, case: :lower)
  defp encode_id(id) when is_binary(id), do: id

  defp encode_binary(nil), do: ""
  defp encode_binary(value) when is_binary(value), do: Base.encode16(value, case: :lower)

  defp integer_string(nil), do: ""
  defp integer_string(value) when is_integer(value), do: Integer.to_string(value)

  # Key order in a JSONB round trip is not stable, so the hash cannot depend on
  # it. Sorting recursively makes the encoding a function of the *content*,
  # which is the only thing tamper evidence is about.
  defp stable_json(nil), do: ""
  defp stable_json(value), do: value |> sort_terms() |> Jason.encode!()

  defp sort_terms(%{} = map) when not is_struct(map) do
    map
    |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    |> Enum.map(fn {key, value} ->
      {to_string(key), sort_terms(value)}
    end)
    |> Jason.OrderedObject.new()
  end

  defp sort_terms(list) when is_list(list), do: Enum.map(list, &sort_terms/1)
  defp sort_terms(%Decimal{} = decimal), do: Decimal.to_string(decimal, :normal)
  defp sort_terms(other), do: other

  @doc """
  Records that a row cannot be verified by this build, with a reason.

  The escape hatch for an encoding that changed before `hash_version` was
  being bumped — which is a real thing that happened here, and which the
  column exists to prevent recurring.

  Deliberately requires naming the exact rows. There is no "mark everything
  that fails" mode, because that is indistinguishable from laundering a
  tampered row, and the count stays in every future report so the gap is
  permanent and visible rather than resolved and forgotten.
  """
  @spec mark_unverifiable(chain_id :: String.t(), seqs :: [integer()]) :: {:ok, non_neg_integer()}
  def mark_unverifiable(chain_id, seqs) when is_list(seqs) do
    {count, _returning} =
      Repo.update_all(
        from(r in "gateway_requests",
          where: r.chain_id == ^chain_id and r.chain_seq in ^seqs
        ),
        set: [hash_version: @unverifiable_version]
      )

    {:ok, count}
  end

  @doc """
  Audits every chain in the ledger, or only `chain_id` when given.

  Walks each chain in `chain_seq` order and reports the **first divergence**
  per chain — past a break every later row is suspect for the same reason, so
  listing them all produces noise rather than evidence.

  **Unverifiable rows are not divergences and do not stop the walk.** A row
  written under an encoding this build cannot compute is a gap in coverage,
  not evidence of tampering, and its stored hash still anchors the next row's
  back-link. Halting there would hide every genuine problem behind it, and
  reporting it as a mismatch is how an auditor teaches people to ignore it.
  They are counted and named in `unverifiable`, so coverage stays honest
  without the alarm crying wolf.

  **Anchored chains** (see the moduledoc): the first retained row of a pruned
  chain is checked *against its anchor* — link and sequence both — instead of
  being skipped, and a chain retention has emptied entirely still appears in
  coverage with zero rows rather than vanishing from the report.

  Options: `:chain_id` to scope the audit, `:since` (a `DateTime`) to audit
  only rows at or after an instant. Under `:since` the walk starts at a row
  whose predecessor is outside the window, so that first row's back-link is
  not checked; its own hash and the sequence still are.
  """
  @spec verify(opts :: keyword()) :: report()
  def verify(opts \\ []) do
    {:ok, report} = Repo.transaction(fn -> verify_in_transaction(opts) end)
    report
  end

  defp verify_in_transaction(opts) do
    anchors = load_anchors(opts[:chain_id])
    chain_ids = opts |> chain_scope(anchors) |> Enum.sort()

    results =
      Enum.map(
        chain_ids,
        &audit_chain(&1, load_rows(&1, opts[:since]), anchors[&1], opts[:since])
      )

    chains = Enum.map(results, &elem(&1, 0))
    findings = Enum.flat_map(results, &elem(&1, 1))

    {unverifiable, divergences} =
      Enum.split_with(findings, &(&1.kind == :unknown_hash_version))

    %{
      # A gap in coverage is not a failed audit. What must never be quiet is a
      # divergence.
      ok?: divergences == [],
      rows: chains |> Enum.map(& &1.rows) |> Enum.sum(),
      chains: chains,
      findings: divergences,
      unverifiable: unverifiable
    }
  end

  # Anchored chains are unioned in: a chain retention has fully pruned holds
  # no rows, and a report that silently dropped it would make "audited
  # nothing" indistinguishable from "verified clean".
  defp chain_scope(opts, anchors) do
    case opts[:chain_id] do
      nil ->
        rows = Repo.all(from r in "gateway_requests", distinct: true, select: r.chain_id)
        Enum.uniq(rows ++ Map.keys(anchors))

      chain_id ->
        [chain_id]
    end
  end

  defp load_anchors(nil) do
    Map.new(
      Repo.all(
        from a in "chain_anchors",
          select: {a.chain_id, %{seq: a.anchor_seq, hash: a.anchor_row_hash}}
      )
    )
  end

  defp load_anchors(chain_id) do
    anchor =
      Repo.one(
        from a in "chain_anchors",
          where: a.chain_id == ^chain_id,
          select: %{seq: a.anchor_seq, hash: a.anchor_row_hash}
      )

    if anchor, do: %{chain_id => anchor}, else: %{}
  end

  defp load_rows(chain_id, since) do
    query =
      from r in "gateway_requests",
        where: r.chain_id == ^chain_id,
        order_by: [asc: r.chain_seq],
        select: %{
          chain_id: r.chain_id,
          chain_seq: r.chain_seq,
          prev_row_hash: r.prev_row_hash,
          idempotency_key: r.idempotency_key,
          requested_model: r.requested_model,
          resolved_model: r.resolved_model,
          backend_id: r.backend_id,
          status: r.status,
          # Schemaless queries carry no type info, so this loads as a
          # NaiveDateTime and would hash differently from what the writer
          # serialized. Cast it back to the column's real type.
          requested_at: type(r.requested_at, :utc_datetime_usec),
          cost_usd: r.cost_usd,
          baseline_cost_usd: r.baseline_cost_usd,
          saving_usd: r.saving_usd,
          policy_source: r.policy_source,
          # v2 additions. Selected unconditionally: a v1 row simply ignores
          # them, and branching the query on version would mean two queries
          # over one chain.
          virtual_key_id: r.virtual_key_id,
          unpriced: r.unpriced,
          baseline_unpriced: r.baseline_unpriced,
          cost_basis: r.cost_basis,
          usage: r.usage,
          counterfactual: r.counterfactual,
          # v3 additions: project and execution-correlation assertions become
          # billing-grouping inputs, so they receive the same tamper evidence.
          project_id: r.project_id,
          application_name: r.application_name,
          environment: r.environment,
          release: r.release,
          workflow_name: r.workflow_name,
          workflow_version: r.workflow_version,
          conversation_id: r.conversation_id,
          trace_id: r.trace_id,
          caller_span_id: r.caller_span_id,
          trace_flags: r.trace_flags,
          tracestate_hash: r.tracestate_hash,
          capture_provenance: r.capture_provenance,
          optimization_cost_micro: r.optimization_cost_micro,
          semantic_cache_net_saving_micro: r.semantic_cache_net_saving_micro,
          economic_admission: r.economic_admission,
          # v5 additions (ADR-0295). Without them every v5 row would
          # recompute over nils and report as a mismatch.
          served_model: r.served_model,
          served_source: r.served_source,
          served_config_fingerprint: r.served_config_fingerprint,
          served_service_tier: r.served_service_tier,
          served_response_id: r.served_response_id,
          stored_hash: r.row_hash,
          hash_version: r.hash_version
        }

    query = if since, do: from(r in query, where: r.requested_at >= ^since), else: query
    Repo.stream(query, max_rows: 500)
  end

  defp audit_chain(chain_id, rows, anchor, since) do
    initial =
      {%{chain_id: chain_id, rows: 0, from: nil, to: nil, anchor_seq: anchor_seq(anchor)}, [],
       nil, false}

    {summary, findings, _previous, _stopped} =
      Enum.reduce(rows, initial, fn row, {summary, findings, previous, stopped} ->
        found =
          cond do
            stopped -> []
            summary.rows == 0 -> start_walk([row], anchor, since)
            true -> List.wrap(row_finding(row, previous))
          end

        summary = %{
          summary
          | rows: summary.rows + 1,
            from: summary.from || row.chain_seq,
            to: row.chain_seq
        }

        {summary, Enum.reverse(found, findings), prev_of(row),
         stopped or Enum.any?(found, &(&1.kind != :unknown_hash_version))}
      end)

    {summary, Enum.reverse(findings)}
  end

  defp anchor_seq(nil), do: nil
  defp anchor_seq(%{seq: seq}), do: seq

  # No anchor, full-chain audit: the chain must start at its genesis row. The
  # writer opens every chain at seq 1, so a later first row means rows were
  # deleted with nothing vouching for them — deletion-shaped, whether by an
  # anchorless prune or by hand.
  defp start_walk([%{chain_seq: 1} | _] = rows, nil, nil), do: walk(rows, nil)

  defp start_walk([first | _], nil, nil) do
    [
      finding(
        first,
        :sequence_gap,
        "chain starts at chain_seq #{first.chain_seq} with no anchor covering the missing prefix"
      )
    ]
  end

  # A :since window starts mid-chain by design; the first back-link is
  # unverifiable there, not suspect.
  defp start_walk(rows, nil, _since), do: walk(rows, nil)

  defp start_walk([first | _] = rows, %{seq: aseq, hash: ahash}, since) do
    cond do
      # The retained chain begins exactly where the prune stopped: check the
      # first back-link against the anchor instead of skipping it. This is
      # what keeps a pruned chain as strongly audited as an intact one.
      first.chain_seq == aseq + 1 ->
        walk(rows, %{chain_seq: aseq, stored_hash: ahash})

      # Rows at or below the anchor are a prune interrupted mid-run: batches
      # delete seq-ascending and atomically, so what remains is a contiguous
      # suffix whose first back-link points at an already-pruned row. The
      # anchor vouches for that region; the walk still checks everything in
      # hand, including the crossing at anchor_seq + 1.
      first.chain_seq <= aseq ->
        walk(rows, nil)

      is_nil(since) ->
        [
          finding(
            first,
            :sequence_gap,
            "expected chain_seq #{aseq + 1} after the anchor at #{aseq}, " <>
              "found #{first.chain_seq}"
          )
        ]

      # Under :since the gap between the anchor and the window's first row is
      # the window's doing, not evidence.
      true ->
        walk(rows, nil)
    end
  end

  # `prev` is nil for the first row examined: under a `:since` window its real
  # predecessor sits outside the audit, and for a whole chain there is none.
  defp walk([], _prev), do: []

  defp walk([row | rest], prev) do
    case row_finding(row, prev) do
      nil ->
        walk(rest, prev_of(row))

      %{kind: :unknown_hash_version} = finding ->
        # Coverage gap, not a break: the stored hash still anchors the next
        # row's back-link, so everything after it is still worth checking.
        [finding | walk(rest, prev_of(row))]

      finding ->
        [finding]
    end
  end

  defp prev_of(row), do: %{chain_seq: row.chain_seq, stored_hash: row.stored_hash}

  defp row_finding(row, prev) do
    cond do
      prev && row.chain_seq != prev.chain_seq + 1 ->
        finding(
          row,
          :sequence_gap,
          "expected chain_seq #{prev.chain_seq + 1}, found #{row.chain_seq}"
        )

      prev && row.prev_row_hash != prev.stored_hash ->
        finding(
          row,
          :broken_link,
          "prev_row_hash does not match the stored hash of chain_seq #{prev.chain_seq}"
        )

      # Checked before recomputing: a row written under an encoding this build
      # cannot produce is unverifiable, not forged, and reporting it as a
      # mismatch is how an auditor teaches people to ignore it.
      not known_hash_version?(row.hash_version) ->
        finding(
          row,
          :unknown_hash_version,
          "row_hash was written under encoding version #{row.hash_version}, " <>
            "which this build cannot compute (current: #{@current_hash_version})"
        )

      row_hash(row, row.hash_version) != row.stored_hash ->
        finding(row, :hash_mismatch, "recomputed row_hash differs from the stored hash")

      true ->
        nil
    end
  end

  defp known_hash_version?(version), do: version in @known_hash_versions

  defp finding(row, kind, detail) do
    %{chain_id: row.chain_id, seq: row.chain_seq, kind: kind, detail: detail}
  end
end
