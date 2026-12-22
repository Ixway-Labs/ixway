defmodule Ixway.Observe.Identity do
  @moduledoc """
  Which conversation a request belongs to, derived rather than trusted.

  If request B's block-hash sequence strictly extends request A's, they are
  provably the same conversation — computed from hashes we already have, no
  header required. That proof only holds *within* a prefix chain: across a
  break (compaction, toolset change, subagent) content proves nothing, and
  identity falls back to the client's asserted key via bridging. Content is
  the ground truth where a chain exists; the header is what stitches the
  chains together. (The original design claimed more —
  reconstruction "without relying on any header" — and was corrected; see
  docs/architecture.md and the ground-truth test in `identity_test.exs`.)

  ## How a request gets a session, in order

  * `:inherited` — it prefix-extends something, so it joins that request's
    session. This is the derived path, and it is the only one that *proves*
    anything.
  * `:response_bridged` — it extends nothing, but it names, by the
    provider's own id, a stored response (`previous_response_id`) or an
    output item (`item_reference`) an earlier request on its key produced
    (`Ixway.Observe.PrefixGraph`). A subagent forked from that response
    joins it here too: one conversation, though not one thread.
  * `:content_bridged` — it extends nothing, but it is carrying an earlier
    request's *response* in its prompt: a compaction summary, or the previous
    turn's reply surviving a toolset change. Content-derived, needs no header,
    and closes the gap the original derivation left
    (`Ixway.Observe.ContentBridge`).
  * `:bridged` — neither, but its key has asserted this session id before. The
    header tier, and the one that only speaks about the *client*.
  * `:opened` — none of the above. A new session, which is a correct outcome
    and not a failure.

  ## Why bridging is not optional

  A prefix root is not a conversation start. A compaction begins a new root
  *inside* the same conversation; every subagent has its own root; a toolset
  change breaks the chain without ending anything. The reference corpus has
  **six prefix roots under one asserted session id** — treating each as a
  session would shred the one view sessions exist to produce.

  ## Disagreement is recorded, never resolved

  When the header says session X and the content extends session Y, both are
  written and the request is flagged. That means either the client is reusing
  ids or we have a bug, and surfacing it is the product; silently picking one
  is how a stitching error becomes invisible. Content wins for the *assignment*
  — it is the stronger evidence — but the assertion is kept beside it.

  ## An asserted key names a sequence of sessions, not one forever

  Bridging exists for breaks *inside* one conversation — they land seconds to
  minutes apart. A client that never restarts (a long-running terminal) keeps
  asserting the same key across conversations that have nothing to do with
  each other, `/clear` included, and nothing about the wire data tells those
  apart from an ordinary break: both are just a root with no provable parent.
  Content can't make that call, so activity does: a request arriving
  well past the bridge target's `last_seen_at` closes it and opens a fresh
  session in its place, via `closed_at` — see `bridge_or_open/1`. This is a
  heuristic, not a proof, and its window is configuration for exactly that
  reason (`idle_boundary_seconds/0`).

  This never touches `:inherited` membership. A prefix-parent join is content
  proof and stands regardless of whether the parent's session has since been
  closed to new bridges — closing only ends a session's turn as the *target*
  of `bridged/1` lookups, it is not an archival state.
  """

  import Ecto.Query

  alias Ixway.Observe.{Harness, Session}
  alias Ixway.Operator.Settings
  alias Ixway.Repo

  @type resolution :: %{
          :session_id => Ecto.UUID.t() | nil,
          :method => :inherited | :response_bridged | :content_bridged | :bridged | :opened,
          :conflict => map() | nil,
          optional(:evidence) => map()
        }

  @doc """
  Resolves the session for one derived request.

  `request` needs `:id`, `:virtual_key_id`, `:session_id` (as asserted),
  `:requested_at`, and `:prefix_parent_id` when one was found.
  """
  @spec resolve(request :: map()) :: resolution()
  def resolve(request) do
    case inherited(request) do
      nil ->
        bridge_or_open(request)

      session ->
        # An inherited session that never carried a key adopts this request's,
        # so a later break can bridge back to it instead of forking.
        if is_nil(session.asserted_key),
          do: claim_asserted_key(session.id, request[:session_id])

        %{session_id: session.id, method: :inherited, conflict: conflict(request, session)}
    end
  end

  @doc """
  Records that a request belongs to a session, keeping the window and count
  current.

  `last_seen_at` moves forward and never backward, so re-deriving history out
  of order cannot rewind a live session.

  `count:` is the caller's claim about membership: `:increment` when this
  derivation moved the request *into* the session, `:keep` (the default) when
  the request was already a member. An unguarded increment is correct exactly
  once, so the caller must make that observation atomically with the
  assignment it describes — `Derive` reads the previous `derived_session_id`
  under a row lock in the same transaction as the write and the touch. The
  recount this replaced was a correlated `COUNT(*)` over the whole session on
  every derive; `recount/1` keeps that exact answer available as
  the reconciler instead of the steady state.
  """
  @spec touch(
          session_id :: Ecto.UUID.t(),
          at :: DateTime.t(),
          opts :: [count: :keep | :increment]
        ) :: :ok
  def touch(session_id, at, opts \\ []) do
    Repo.update_all(
      from(s in Session,
        where: s.id == ^session_id,
        update: [
          set: [
            last_seen_at: fragment("greatest(?, ?)", s.last_seen_at, ^at),
            updated_at: ^DateTime.utc_now()
          ],
          inc: [request_count: ^count_step(Keyword.get(opts, :count, :keep))]
        ]
      ),
      []
    )

    :ok
  end

  defp count_step(:keep), do: 0
  defp count_step(:increment), do: 1

  @doc """
  Sets `request_count` to the exact number of member requests.

  The reconciler for `touch/3`'s guarded increment. Two callers: `Derive`,
  on the vacated side when a re-derivation moves a request between sessions
  (inside the same transaction as the move, where an increment cannot
  express "one fewer over there"); and `Accretion.reset/1`, so
  `mix ixway.reingest --reset-accretion` converges to exact counts even if
  an increment was ever lost.
  """
  @spec recount(session_id :: Ecto.UUID.t()) :: :ok
  def recount(session_id) do
    Repo.update_all(
      from(s in Session,
        where: s.id == ^session_id,
        update: [
          set: [
            request_count:
              fragment(
                "(SELECT count(*) FROM gateway_requests WHERE derived_session_id = ?)",
                s.id
              ),
            updated_at: ^DateTime.utc_now()
          ]
        ]
      ),
      []
    )

    :ok
  end

  defp inherited(%{prefix_parent_id: parent_id}) when is_binary(parent_id) do
    Repo.one(
      from r in "gateway_requests",
        join: s in Session,
        on: s.id == r.derived_session_id,
        where: r.id == ^Ecto.UUID.dump!(parent_id),
        select: %{id: type(s.id, Ecto.UUID), asserted_key: s.asserted_key}
    )
  end

  defp inherited(_request), do: nil

  # The provider's own word first, then content, then the header. A
  # continuation whose named parent could not price it (`PrefixGraph`)
  # still names the request it continued, on the same key: by its
  # response id, or by the id of an output item it returned. That is
  # stronger evidence about *this* conversation than a shared block. A
  # shared block is evidence about *this* conversation; an asserted key is
  # evidence about this *client*, and the original derivation had only the
  # second, which is why every prefix break fell back to the header. See
  # `Ixway.Observe.ContentBridge`.
  defp bridge_or_open(request) do
    case session_of(request[:response_bridge]) do
      nil ->
        content_or_header(request)

      # As for an inherited session: the asserted key is adopted where the
      # session has none, and a disagreement is recorded, not resolved.
      session ->
        if is_nil(session.asserted_key),
          do: claim_asserted_key(session.id, request[:session_id])

        %{
          session_id: session.id,
          method: :response_bridged,
          conflict: conflict(request, session, :response)
        }
    end
  end

  defp session_of(nil), do: nil

  defp session_of(request_id) do
    Repo.one(
      from r in "gateway_requests",
        join: s in Session,
        on: s.id == r.derived_session_id,
        where: r.id == ^Ecto.UUID.dump!(request_id),
        select: %{id: type(s.id, Ecto.UUID), asserted_key: s.asserted_key}
    )
  end

  defp content_or_header(request) do
    case content_bridged(request[:content_bridge]) do
      {session_id, evidence} ->
        %{session_id: session_id, method: :content_bridged, conflict: nil, evidence: evidence}

      nil ->
        case bridged(request) do
          nil -> %{session_id: open(request), method: :opened, conflict: nil}
          session -> reuse_or_renew(session, request)
        end
    end
  end

  # The caller found the match from settlement-written blocks and has already
  # ensured it is derived, so its session is readable here. A match whose
  # parent still has no session is not an error — a parent that is itself
  # ineligible for derivation (no usage, a `count_tokens` probe) never gets
  # one, and falling through to the header tier is the right answer then.
  defp content_bridged(nil), do: nil

  defp content_bridged(%{parent_id: parent_id} = match) do
    case Repo.one(
           from r in "gateway_requests",
             where: r.id == ^Ecto.UUID.dump!(parent_id),
             select: type(r.derived_session_id, Ecto.UUID)
         ) do
      nil -> nil
      session_id -> {session_id, match}
    end
  end

  # The bridge target is only still the same conversation while it is
  # recently active. Past the idle boundary, matching the asserted key means
  # "same terminal" rather than "same conversation" — so the old session's
  # turn as a bridge target ends and this request opens a new one instead of
  # extending it indefinitely.
  defp reuse_or_renew(session, request) do
    if idle_expired?(session, request) do
      close(session.id)
      %{session_id: open(request), method: :opened, conflict: nil}
    else
      %{session_id: session.id, method: :bridged, conflict: nil}
    end
  end

  defp idle_expired?(session, request) do
    DateTime.diff(request.requested_at, session.last_seen_at, :second) >
      idle_boundary_seconds()
  end

  # `is_nil` in the WHERE, same reason as `claim_asserted_key/2`: a concurrent
  # derive past the same boundary closes the same session redundantly rather
  # than racing to reopen it twice, and `sessions_asserted_key_idx`'s partial
  # index (only one open row per key) is what actually settles that race —
  # this just keeps `closed_at` from being bumped pointlessly on the loser.
  defp close(session_id) do
    Repo.update_all(
      from(s in Session, where: s.id == ^session_id and is_nil(s.closed_at)),
      set: [closed_at: DateTime.utc_now(), updated_at: DateTime.utc_now()]
    )

    :ok
  end

  # Generous enough that no single day of real, continuous work closes a
  # session out from under itself — every break bridging exists for
  # (compaction, subagent, toolset change) lands seconds to minutes apart,
  # nowhere near this. Configuration, not a constant, for the reason
  # `Classify`'s phrase table is: it is a guess about usage patterns ixway
  # has not measured yet, and `mix ixway.audit` against real traffic is where
  # tuning it starts.
  @doc "How long an asserted key's session may sit idle before a new request reopens it."
  @spec idle_boundary_seconds() :: pos_integer()
  def idle_boundary_seconds,
    do: Settings.value!("sessions.identity_idle_boundary_seconds")

  # A session opened by a request that asserted nothing carries no
  # `asserted_key`, and `bridged/1` looks a session up *by* that key — so once
  # a later request in the same conversation did assert one, it could never
  # find the session it belongs to, and the first genuine prefix break opened a
  # second session for one conversation.
  #
  # Claiming the key on first sight fixes that. `is_nil` in the WHERE makes it
  # a one-way claim: an existing key is never overwritten, so two clients
  # reusing ids cannot steal each other's sessions, and the mismatch still
  # surfaces through `conflict/2`.
  defp claim_asserted_key(_session_id, nil), do: :ok

  defp claim_asserted_key(session_id, asserted_key) do
    Repo.update_all(
      from(s in Session, where: s.id == ^session_id and is_nil(s.asserted_key)),
      set: [asserted_key: asserted_key, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  defp bridged(%{session_id: asserted} = request) when is_binary(asserted) do
    Session
    |> where([s], s.asserted_key == ^asserted and is_nil(s.closed_at))
    |> scope_key(request[:virtual_key_id])
    |> select([s], %{
      id: type(s.id, Ecto.UUID),
      asserted_key: s.asserted_key,
      last_seen_at: s.last_seen_at
    })
    |> Repo.one()
  end

  defp bridged(_request), do: nil

  defp open(request) do
    id = Ecto.UUID.generate()

    # `sessions_asserted_key_idx` allows at most one *open* row per key, and
    # two derive jobs for the same conversation — or the same renewal, past
    # `bridge_or_open/1`'s idle boundary — can reach here at once, since Oban
    # runs the derive queue at concurrency 5. A bare insert raised on the
    # loser, which Oban then retried; correct in the end, but it turned an
    # ordinary race into an error-logged failure. Conflict-ignore, then read
    # back the winner.
    {count, _returning} =
      Repo.insert_all(
        Session,
        [
          %{
            id: id,
            virtual_key_id: request[:virtual_key_id],
            asserted_key: request[:session_id],
            source: source(request),
            # The opening request's client-asserted identity, lifted to the
            # session so "sessions for this person" is a session-table
            # query. First request only, on purpose:
            # a session's identity is decided when it opens, and a later
            # request disagreeing is `conflict/2`'s business, not an update.
            account_uuid: request[:account_uuid],
            device_id: request[:device_id],
            asserted_user: request[:asserted_user],
            harness: Harness.derive(request),
            harness_source: Harness.source(request),
            # Only from an allowlisted user agent of the same harness;
            # never the raw header (`Harness.client_version/1`).
            client_version: Harness.client_version(request),
            started_at: request.requested_at,
            last_seen_at: request.requested_at,
            request_count: 0,
            # Explicitly zero, not absent: the column moves by `inc:` now
            # (`Tree.shift_total/2`), and NULL + delta is NULL.
            tree_total_tokens: 0,
            inserted_at: DateTime.utc_now(),
            updated_at: DateTime.utc_now()
          }
        ],
        on_conflict: :nothing
      )

    if count == 1 do
      id
    else
      case bridged(request) do
        nil -> id
        session -> session.id
      end
    end
  end

  # The client said one thing and its content proves another. Both are kept.
  defp conflict(request, session, evidence \\ :prefix)

  defp conflict(%{session_id: asserted}, %{asserted_key: inherited_key}, evidence)
       when is_binary(asserted) and is_binary(inherited_key) and asserted != inherited_key do
    %{
      "kind" => "asserted_vs_derived",
      "asserted" => asserted,
      "derived_from_prefix" => inherited_key,
      "resolution" => "derived",
      "why" => why(evidence)
    }
  end

  defp conflict(_request, _session, _evidence), do: nil

  defp why(:prefix),
    do:
      "the block-hash sequence strictly extends a request in another session; " <>
        "content is stronger evidence than a header, but the assertion is kept"

  defp why(:response),
    do:
      "the request names the stored response or output item of a request in another session; " <>
        "the provider's id is stronger evidence than a header, but the assertion is kept"

  defp source(%{session_source: source}) when is_binary(source), do: source
  defp source(%{session_id: id}) when is_binary(id), do: "client_header"
  defp source(_request), do: "derived"

  # Identity works in loaded (string) UUIDs throughout, because Derive hands
  # them over that way and every query here goes through an Ecto schema.
  # Schemaless queries elsewhere take the dumped binary; mixing the two is the
  # trap this comment exists to stop.
  defp scope_key(query, nil), do: where(query, [s], is_nil(s.virtual_key_id))
  defp scope_key(query, key_id), do: where(query, [s], s.virtual_key_id == ^to_string(key_id))
end
