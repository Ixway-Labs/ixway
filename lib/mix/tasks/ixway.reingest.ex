defmodule Mix.Tasks.Ixway.Reingest do
  @shortdoc "Re-derives the observation plane over historical requests"

  @moduledoc """
  Replays derivation over requests already in the ledger.

  Raw capture is the source of truth and every derived table is
  reproducible from it, and this is the task that makes that a property rather
  than an aspiration: **a parser bug becomes a re-run, not permanent data
  loss.** Harness wire formats churn per release, so this will be used.

  Because `Ixway.Observe.Derive` owns only columns it computes from inputs it
  does not, re-deriving converges — running this twice leaves the same rows.
  It enqueues rather than computing inline, so a backfill over a large ledger
  is bounded by the `:derive` queue rather than by one long-running task.

  ## Usage

      mix ixway.reingest --undelivered      # rows never derived (the default)
      mix ixway.reingest --all
      mix ixway.reingest --since 2026-08-01
      mix ixway.reingest --session <id>
      mix ixway.reingest --request <uuid>
      mix ixway.reingest --stale            # derived by an older derive_version

  `--dry-run` reports the count without enqueuing.

  ## `--reset-accretion`

  Accretion is deliberately not idempotent (`Ixway.Observe.Accretion.reset/1`
  explains why): re-deriving an already-accreted request skips its thread, so
  a plain reingest cannot repair a wrongly-accreted session. This flag calls
  `Accretion.reset/1` on every derived session the scoped requests belong to,
  then enqueues the *whole* of each of those sessions — reset is session-wide,
  so the rebuild has to be too. Typically paired with `--session`.

  This is also the backfill path for the tool-call layer (ADR-0026):
  `tool_calls` rows and spawn edges are absorbed at accretion, so threads
  accreted before the layer existed have none until reset and re-derived.
  The audit's "tool-call pairing" check counts what remains.

  ## `--rewalk`

  Blocks are normally written at settlement, so they exist whether or not
  capture was retained. Two cases need them rebuilt from stored bytes instead:
  requests that settled before block walking existed, and a change to
  canonicalization that makes previously-written hashes stale.

  `--rewalk` does that, and it needs the captured body — so it only reaches
  requests whose capture was retained, and it says how many it could not.
  That asymmetry is the point rather than a limitation: identity is normally
  derived without capture, and this path exists for the backfill case where
  there was no settlement-time walk to inherit.

  **It refuses without an explicit scope** (ADR-0036). `--rewalk` is a
  modifier, and the default scope is `is_nil(derived_at)` — so a bare
  `mix ixway.reingest --rewalk` on any already-derived plane matches nothing
  and reports success having done zero work. That is exactly the shape of a
  repair that looks applied and is not, and it once wasted an investigation
  into 805 blockless `/v1/completions` rows. Name the rows: `--session`,
  `--request`, `--since`, `--stale`, `--all`, or `--undelivered` to ask for
  the default on purpose.

  ## `--rewalk` is also the only path that re-classifies

  `request_class`, `request_subclass`, `class_method`, `class_confidence` and
  `in_thread` are written once, at settlement. A plain reingest re-derives
  identity, attribution and threading but leaves all five where they were —
  `write_settlement_fields/4` is on the `--rewalk` path and nowhere else. So
  **a classifier fix does not reach history until somebody asks it to.**

  That is why it matters concretely right now: every Codex/Responses request
  recorded before ADR-0075 carries `utility` / `probe` / `in_thread=false`,
  because the classifier read `tools` and `max_tokens` off a body that
  states neither. Those rows are priced and indexed and invisible to
  threading, turn extraction and fingerprinting until re-classified. The
  repair is both flags together —

      mix ixway.reingest --rewalk --reset-accretion --since 2026-08-09

  — because `--rewalk` rewrites the verdict and `--reset-accretion` is what
  lets the now-in-thread requests actually accrete (accretion is not
  idempotent, so a request already marked accreted is skipped). Expect
  `mix ixway.audit`'s fingerprint-coverage check to flag the newly eligible
  turns until the fingerprint backfill catches up, and the extraction coverage
  meter to drop before it rises: that is the denominator becoming visible,
  not a regression.

  A no-capture deployment has no body to re-walk and cannot be repaired.
  Its Codex history stays unthreaded, which is the honest state.
  """

  use Mix.Task

  @requirements ["app.start"]

  import Ecto.Query

  alias Ixway.Observe.{Accretion, Blocks, CaptureBody, Classify, Derive, Replay, Settlement}
  alias Ixway.Observe.Blocks.Store
  alias Ixway.Pricing
  alias Ixway.Repo

  @switches [
    all: :boolean,
    rewalk: :boolean,
    undelivered: :boolean,
    stale: :boolean,
    reset_accretion: :boolean,
    since: :string,
    session: :string,
    request: :string,
    dry_run: :boolean,
    limit: :integer
  ]

  # Every switch that names which rows to touch. `--undelivered` is the
  # default made explicit, and it counts: asking for the default on purpose
  # is a scope, silently inheriting it under `--rewalk` is the trap.
  @scope_switches [:all, :since, :session, :request, :stale, :undelivered]

  @impl Mix.Task
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: @switches)

    ensure_rewalk_scope!(opts)

    ids = opts |> scope() |> Repo.all()

    if opts[:dry_run] do
      Mix.shell().info(
        "#{length(ids)} request(s) would be #{if opts[:rewalk], do: "re-walked and ", else: ""}enqueued"
      )
    else
      ids = if opts[:reset_accretion], do: reset_accretion(ids), else: ids
      if opts[:rewalk], do: rewalk(ids)

      Enum.each(ids, &Derive.enqueue/1)
      Mix.shell().info("enqueued #{length(ids)} request(s) on the :derive queue")
    end
  end

  # A modifier whose default scope makes it a no-op reports success having
  # done nothing, which reads identically to a repair that worked (ADR-0036).
  # Refusing costs one flag and cannot be misread.
  #
  # `&&`, not `and`: an absent switch is `nil` rather than `false`, and `nil
  # and _` raises `BadBooleanError`. Every run without `--rewalk` — which is
  # most of them — went down that clause.
  defp ensure_rewalk_scope!(opts) do
    if opts[:rewalk] && not Enum.any?(@scope_switches, &opts[&1]) do
      Mix.raise("""
      --rewalk needs an explicit scope.

      It is a modifier, not a scope: on its own it inherits the default
      `never derived` selection, which on an already-derived plane matches
      no rows and reports success having re-walked nothing.

      Name the rows — --session, --request, --since, --stale, --all — or
      pass --undelivered to ask for the default deliberately.
      """)
    end
  end

  # Returns the scoped ids widened to every member of each reset session:
  # `Accretion.reset/1` clears the whole derived session, so enqueuing only
  # the originally-scoped rows would leave the rest cleared and never rebuilt.
  defp reset_accretion(ids) do
    dumped = Enum.map(ids, &Ecto.UUID.dump!/1)

    derived =
      Repo.all(
        from r in "gateway_requests",
          where: r.id in ^dumped and not is_nil(r.derived_session_id),
          distinct: true,
          select: r.derived_session_id
      )

    Enum.each(derived, fn session_id ->
      {:ok, loaded} = Ecto.UUID.load(session_id)
      Accretion.reset(loaded)
    end)

    members =
      Repo.all(
        from r in "gateway_requests",
          where: r.derived_session_id in ^derived,
          select: type(r.id, Ecto.UUID)
      )

    Mix.shell().info(
      "cleared accretion for #{length(derived)} derived session(s) spanning #{length(members)} request(s)"
    )

    Enum.uniq(ids ++ members)
  end

  defp rewalk(ids) do
    {walked, skipped} =
      Enum.reduce(ids, {0, 0}, fn id, {walked, skipped} ->
        case rewalk_one(id) do
          :ok -> {walked + 1, skipped}
          :skip -> {walked, skipped + 1}
        end
      end)

    Mix.shell().info("re-walked #{walked} request(s); #{skipped} had no usable captured body")
  end

  defp rewalk_one(id) do
    with %{body: body} = capture <- capture_for(id),
         # Settlement never walks an embeddings body (ADR-0293); a re-walk
         # that did would mint the blocks and the verdict it refused.
         false <- capture.ingress_dialect == "openai_embeddings",
         decoded = decode(body),
         [_first | _rest] = blocks <- Blocks.walk(decoded) do
      Store.put(id, blocks, capture.key_allows, :input)
      rewalk_response(id, capture)
      write_settlement_fields(id, blocks, decoded, capture)
      :ok
    else
      _no_usable_body -> :skip
    end
  end

  # Settlement walks both sides, so a backfill that walked only the request
  # would leave output attribution permanently empty — the same partial-mirror
  # trap that made block-only backfills produce inert rows.
  defp rewalk_response(_id, %{response_body: nil}), do: :ok

  defp rewalk_response(id, capture) do
    case Replay.response(CaptureBody.response_body(capture), dialect(capture),
           stream: capture.stream
         ) do
      {:ok, %{blocks: []}} ->
        :ok

      {:ok, response} ->
        Store.put(id, Blocks.walk_response(response.blocks), capture.key_allows, :output)
    end
  rescue
    _exception -> :ok
  end

  defp dialect(%{ingress_dialect: dialect}) when is_binary(dialect),
    do: String.to_existing_atom(dialect)

  defp dialect(_capture), do: :anthropic

  defp capture_for(id) do
    id
    |> stored_capture()
    |> with_body()
  end

  defp with_body(nil), do: nil

  defp with_body(capture) do
    case CaptureBody.request_body(capture) do
      nil -> nil
      body -> Map.put(capture, :body, body)
    end
  end

  defp stored_capture(id) do
    Repo.one(
      from c in "raw_captures",
        join: g in "gateway_requests",
        on: g.id == c.gateway_request_id,
        left_join: k in "virtual_keys",
        on: k.id == g.virtual_key_id,
        where: c.gateway_request_id == ^Ecto.UUID.dump!(id),
        where: not is_nil(c.request_body) or not is_nil(c.request_chunks),
        select: %{
          request_body: c.request_body,
          request_chunks: c.request_chunks,
          request_sha256: c.request_sha256,
          response_body: c.response_body,
          response_codec: c.response_codec,
          stream: g.stream,
          ingress_dialect: g.ingress_dialect,
          path: c.path,
          usage: g.usage,
          agent_id: g.agent_id,
          key_allows: coalesce(k.raw_capture, true),
          key_role: k.role
        }
    )
  end

  # EVERY column settlement writes, not just the block ones. Backfilling blocks
  # alone leaves the row inert: the prefix scan requires total_input_tokens, so
  # a partial backfill produces a fully-derived row that resolves to nothing
  # and reports itself as ineligible rather than as unfinished.
  defp write_settlement_fields(id, blocks, decoded, capture) do
    # `key_role` mirrors settlement's context exactly: without it a rewalk
    # would reclassify extraction traffic as main and pull it into threads —
    # the loop rule silently undone by a backfill.
    verdict =
      Classify.classify(decoded, %{
        agent_id: capture.agent_id,
        path: capture.path,
        key_role: capture.key_role
      })

    fields =
      blocks
      |> Store.request_fields()
      |> Map.merge(%{
        total_input_tokens: Pricing.total_input(capture.usage),
        request_class: Atom.to_string(verdict.class),
        request_subclass: verdict.subclass && Atom.to_string(verdict.subclass),
        class_method: Atom.to_string(verdict.method),
        class_confidence: Atom.to_string(verdict.confidence),
        in_thread: verdict.in_thread?,
        previous_response_id: previous_response_id(decoded, capture),
        item_reference_id: item_reference_id(decoded, capture),
        inline_derive_version: 0
      })
      |> Map.to_list()

    Repo.update_all(
      from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(id)),
      set: fields
    )
  end

  # Settlement's own reading, from the captured body: a row settled
  # before the column existed links once re-walked and re-derived.
  defp previous_response_id(decoded, %{ingress_dialect: "responses"}),
    do: Settlement.previous_response_id(decoded, :responses)

  defp previous_response_id(_decoded, _capture), do: nil

  defp item_reference_id(decoded, %{ingress_dialect: "responses"}),
    do: Settlement.item_reference_id(decoded, :responses)

  defp item_reference_id(_decoded, _capture), do: nil

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, %{} = decoded} -> decoded
      _undecodable -> %{}
    end
  end

  defp scope(opts) do
    base =
      from(r in "gateway_requests",
        order_by: [asc: r.requested_at],
        select: type(r.id, Ecto.UUID)
      )

    base
    |> filter(opts)
    |> then(fn query ->
      case opts[:limit] do
        nil -> query
        limit -> limit(query, ^limit)
      end
    end)
  end

  defp filter(query, opts) do
    cond do
      opts[:request] -> where(query, [r], r.id == ^Ecto.UUID.dump!(opts[:request]))
      opts[:session] -> where(query, [r], r.session_id == ^opts[:session])
      opts[:since] -> where(query, [r], r.requested_at >= ^Mix.Ixway.parse_since!(opts[:since]))
      opts[:all] -> query
      opts[:stale] -> where(query, [r], r.derive_version < ^Derive.derive_version())
      # The default is the safe one: rows that have never been derived at all.
      true -> where(query, [r], is_nil(r.derived_at))
    end
  end
end
