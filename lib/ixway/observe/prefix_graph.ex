defmodule Ixway.Observe.PrefixGraph do
  @moduledoc """
  Which earlier request this one extends, and by exactly how many tokens.

  This is the mechanism that makes attribution *exact* rather than estimated.
  When request N is a verified strict prefix-extension of N−1, the
  difference in total prompt size is the **precise** token cost of the appended
  suffix — free, tokenizer-free, and immune to cache-TTL distortion. No
  estimate, no `count_tokens` call, no API key.

  On the reference corpus it resolves nine edges with deltas
  `1046, 540, 2495, 9679, 4723, 3289, 2755, 1533, 4748`.

  ## Never attribute from the cache split

  `cache_read` / `cache_creation` / `input` is *not* a decomposition of the
  prompt. TTL expiry and the 20-block lookback move tokens between those
  buckets for reasons that have nothing to do with what the client sent, so
  differencing them attributes content to whichever bucket the cache happened
  to be in. Only the **total** is differenced here; the split powers cache
  diagnostics and nothing else.

  ## Candidate rejection is asymmetric, and deliberately so

  A wrongly *accepted* parent produces a small wrong delta. A wrongly
  *rejected* one turns an incremental extension into a full re-charge of the
  entire prompt — on this corpus that is the difference between billing 2,361
  tokens and billing 107,538. So the gates below are narrow, and each one
  exists because differencing across it would be meaningless rather than
  merely unusual:

  * **a different model** — token counts are not comparable across tokenizer
    families, which is what `model_switch` names;
  * **no usage at all** — differencing against an unknown prompt size would
    dump the child's *entire* prompt onto the suffix;
  * **a negative delta** — on a verified strict prefix this cannot come from
    content, so it is a fact about that candidate's usage record. The
    candidate is skipped and the scan continues rather than the request being
    declared a root.

  ## Stored-state continuations

  A Responses request with `store: true` state can send only its new input
  and name the response it continues in `previous_response_id`. It shares no
  content prefix with that request, so the content path below would make it
  a root: its whole provider-side prompt re-charged, its session lost, its
  thread broken. Such a request is linked first, and only, by that id: to
  the latest earlier Responses request **on the same virtual key** whose
  `served_response_id` equals it. Both columns are settlement-written, so
  this is as order-independent as the content path.

  The edge is recorded as `link: :previous_response` (`prefix_link`), and the
  delta keeps its meaning: the growth of the provider-reported prompt over
  the parent's, `total_input_tokens` minus the parent's. The provider's
  prompt for the child is the parent's prompt, the parent's reply and the
  new input, exactly what a client replaying its history would have sent, so
  the delta is the replayed turn's delta. What differs is only which blocks
  carry it: the child's visible sequence holds just its new input, so
  attribution and accretion add the parent's visible output, the reply a
  replay would have carried (`Ixway.Observe.Derive`,
  `Ixway.Observe.Accretion`).

  The same gates as a content candidate hold, for the same reasons: the same
  agent, a known prompt size, the same model and a non-negative delta, and a
  compaction stays a compaction root. A named parent that fails one is not
  linked, and the content path runs as before. On a model change the break
  is `model_switch` against that named parent, which is the request it
  continued. Except for another agent's request, a rejected named parent
  still carries the session and the thread (`previous_response_bridge` in
  the break detail): it is the request the child continued, it just cannot
  price it.

  A prompt smaller than its named parent's has documented causes. Reasoning
  models before the gpt-5.6 family keep reasoning only within the current
  user turn, so the first request of a new user turn drops the previous
  turn's tool-loop reasoning and can be smaller than the last request of
  that turn. Server-side compaction (`context_management`) shrinks the
  prompt too, and nothing in the body marks it, so it arrives here as
  `negative_delta` rather than as a compaction; so does `truncation: "auto"`.
  As the content scan skips a negative-delta candidate and keeps scanning,
  the named path then walks up the chain the provider named, each
  request's own `previous_response_id`, to the nearest ancestor whose
  prompt the child's covers (`named_chain/2`, bounded at
  50 requests in one recursive query). That ancestor becomes the parent:
  the link is still `previous_response`, and `"previous_response_via"` in
  the detail lists the requests in between, oldest first, ending with the
  named one. Their visible blocks are the span the delta is spread over
  and the named request's thread is the one continued. The walk stops at
  another agent's request, a different model or an unknown prompt size,
  which cannot be differenced either. When nothing fits, the child is
  bridged to the named parent and charged its whole prompt.

  The walk fits by prompt size, not by content: the provider's state is not
  in the body, so there is no prefix to verify. For reasoning dropped at a
  user turn the fit is exact up to that reasoning. Under truncation or
  compaction the ancestor's prompt is no longer a prefix of the child's,
  and a delta against it would be small with the rest booked as replay. The
  child's cache reads tell the two apart: a fitting ancestor whose prompt
  the child read less than half of from cache is not used, and the child
  is bridged as if nothing fit, with `"previous_response_walk" =>
  "cache_short"` in the detail (the bounds are at the walk). The
  detail's `"previous_response_via"` shows how far a used walk went.

  A continuation charged its whole prompt (`previous_response_bridge`, or
  `session_bridge` for a subagent forked from another agent's response)
  records the chain it continues in `"previous_response_history"`: the
  named request and its ancestors up the same chain, oldest first, under
  the same bound, stopping before a compaction, which replaced everything
  older. Its own blocks are only its new input, so attribution spreads the
  whole-prompt charge over that history's visible blocks and its own, as a
  replaying client's root spreads it over its replayed history. Only the
  nearest request's reasoning output takes a share: the chain's earlier
  reasoning is what the provider dropped. A compaction is not spread this
  way, and neither is a reply Ixway translated (`resp_ixway_…`, before
  stored state was kept to native backends), whose backend received only
  the new turn; neither walks.

  Unlike the walk, the history does not stop at another agent's request: a
  forked subagent was charged for re-reading those turns, so its charge
  spreads over them, though it is never measured against them. Those rows
  name the parent agent's messages, which the subagent's own thread does
  not hold, so the session tree places that share in the session's
  unmatched residual rather than under the subagent. Session totals are
  unchanged.

  Both read settlement-written columns only, so derive order cannot change
  them. A request up the chain that another node has not settled yet when
  the child is derived ends the chain there, as an unsettled named parent
  does; a re-derive reads the whole chain.

  ## Stored items named by reference

  A client that stores its responses can instead resend its whole history
  with each earlier output item replaced by an `item_reference` to that
  item's id, naming no response (the Vercel AI SDK's default). Everything
  but the references is resent, and the references themselves are walked
  as assistant blocks, so the content path links such a request as it
  links any replay. When content finds no parent (a model, toolset or
  system prompt change), the last reference still names the request that
  produced it: settlement records each response's output item ids
  (`served_item_ids`) and each request's last reference
  (`item_reference_id`). That request carries the session
  (`session_bridge`) and the break is diagnosed against it, so the thread
  continues its thread (ADR-0282). It never prices the request: the
  request resent its history, so its break is a break, as for any replay.

  An id with no such request on the key — another key's response, one Ixway
  never relayed, a parent pruned by retention or not yet settled — is
  recorded in the break detail as `"previous_response" => "unresolved"`.
  `Ixway.Observe.Derive` gives a just-settled child a 30 second grace for a
  parent still being written. Past it the child stays a root: nothing
  revisits it when the parent lands later (written by another node, or
  behind a backlogged writer), and only a re-derive (`mix ixway.reingest
  --request`, with `--reset-accretion` for its thread) links it.

  ## Order independence

  The scan reads `first_block_hash` and `total_input_tokens`, both written at
  settlement rather than by the deriver. A request is therefore a usable parent
  the moment its ledger row exists, so deriving out of order cannot silently
  select a shallower ancestor — the failure mode that is invisible because
  block sequences nest transitively, and a shallower ancestor is still a
  perfectly *valid* strict prefix.
  """

  import Ecto.Query

  alias Ixway.Observe.Blocks
  alias Ixway.Observe.Blocks.Sequence
  alias Ixway.Repo

  @type break_reason :: :compaction | :model_switch | :tools_change | :system_change | :root

  @type link :: :content | :previous_response

  @type edge :: %{
          :parent_id => Ecto.UUID.t() | nil,
          :delta => integer() | nil,
          :break => break_reason() | nil,
          :detail => map(),
          optional(:link) => link() | nil
        }

  # Two genuinely separate conversations that open identically are otherwise
  # indistinguishable. Exact replays are already handled by the idempotency key.
  @idle_window_seconds 30 * 60

  @max_candidates 50

  # How far up a named chain the walk reads, in one recursive query. A
  # stored conversation longer than this keeps its oldest turns out of a
  # whole-prompt spread; their share falls on the turns that were read.
  @max_named_ancestors 50

  # One step resolves an id as `response_parent/1` does: the latest earlier
  # Responses request on the child's key that served it, through the
  # served-response index. `requested_at` falls at every step, so the walk
  # cannot cycle. Two literal statements, the key's match being the only
  # difference, so the planner can use the partial index on the keyed one.
  named_chain_sql = fn key_match ->
    """
    WITH RECURSIVE chain(id, previous_response_id, requested_at, agent_id,
                         resolved_model, total_input_tokens, request_class, depth) AS (
      SELECT id, previous_response_id, requested_at, agent_id, resolved_model,
             total_input_tokens, request_class, 0
      FROM gateway_requests WHERE id = $1
      UNION ALL
      SELECT g.id, g.previous_response_id, g.requested_at, g.agent_id, g.resolved_model,
             g.total_input_tokens, g.request_class, c.depth + 1
      FROM chain c
      CROSS JOIN LATERAL (
        SELECT g.* FROM gateway_requests g
        WHERE g.served_response_id = c.previous_response_id
          AND g.ingress_dialect = 'responses'
          AND #{key_match}
          AND g.requested_at < c.requested_at
        ORDER BY g.requested_at DESC, g.chain_seq DESC
        LIMIT 1
      ) g
      WHERE c.depth < $2 AND c.previous_response_id IS NOT NULL
    )
    SELECT id, agent_id, resolved_model, total_input_tokens, request_class
    FROM chain ORDER BY depth
    """
  end

  @named_chain named_chain_sql.("g.virtual_key_id = $3")
  @named_chain_keyless named_chain_sql.("g.virtual_key_id IS NULL")

  @doc """
  Resolves one request's place in the prefix graph.

  Three outcomes, and the third is not a failure:

  * `%{parent_id: id, delta: n}` — a verified strict prefix extension;
  * `%{break: reason}` — no parent, with a diagnosed reason;
  * all `nil` — **ineligible**: the request carried no usage to difference, so
    it has no place in the graph at all. Calling a quota probe a "root" is a
    lie the waste report would go on to price.

  `request` may carry its `:visible_sequence` already read — the derive job
  reads a request's blocks once for every step (ADR-0145) — or it is read
  here. Likewise its `:named_parent`, `response_parent/1`'s answer, which the
  derive job asks first to decide whether to wait for a parent still being
  written.
  """
  @spec resolve(request :: map()) :: edge()
  def resolve(request) do
    if eligible?(request),
      do:
        resolve_named(
          request,
          Map.get_lazy(request, :named_parent, fn -> response_parent(request) end)
        ),
      else: %{parent_id: nil, delta: nil, break: nil, detail: %{}, link: nil}
  end

  defp resolve_named(_request, {:ok, parent, delta, via}),
    do: %{
      parent_id: parent.id,
      delta: delta,
      break: nil,
      detail: via_detail(via),
      link: :previous_response
    }

  defp resolve_named(request, named) do
    request
    |> resolve_by_content()
    |> with_named_parent(named)
    |> with_referenced_item(request)
  end

  defp resolve_by_content(request) do
    current = Map.get_lazy(request, :visible_sequence, fn -> visible_sequence(request.id) end)

    request
    |> parent(current)
    |> case do
      {:ok, parent, delta} ->
        %{parent_id: parent.id, delta: delta, break: nil, detail: %{}, link: :content}

      {:none, rejected} ->
        {reason, detail} = diagnose(request)

        detail =
          detail
          |> Map.put("rejected", rejected)
          # Persisted alongside the reason so a spurious root is legible in
          # the row itself, not only in a telemetry counter someone has to
          # already suspect.
          |> Map.put("candidates_exhausted", length(rejected) >= @max_candidates)

        %{parent_id: nil, delta: nil, break: reason, detail: detail, link: nil}
    end
  end

  # A continuation whose named parent could not be linked says why, on the
  # break, so a root that should have been a child is legible in its row. A
  # content parent found instead is kept: the named one failed a gate.
  defp with_named_parent(edge, :none), do: edge
  defp with_named_parent(%{parent_id: id} = edge, _named) when is_binary(id), do: edge

  # A model change is diagnosed against the request the child named, since
  # that is the one it continued. A compaction keeps its own reason, which
  # outranks it as it does in `diagnose/1`.
  defp with_named_parent(%{break: break} = edge, {:reject, "model_differs", parent, request})
       when break != :compaction do
    %{
      edge
      | break: :model_switch,
        detail:
          edge.detail
          |> Map.merge(%{
            "reference_id" => parent.id,
            "from" => parent.resolved_model,
            "to" => request[:resolved_model]
          })
          |> named_detail("model_differs", parent, request)
    }
  end

  defp with_named_parent(edge, {:reject, why, parent, request}),
    do: %{edge | detail: named_detail(edge.detail, why, parent, request)}

  defp with_named_parent(edge, :unresolved),
    do: %{edge | detail: Map.put(edge.detail, "previous_response", "unresolved")}

  # A named parent that fails a delta gate is still the request this one
  # continued, on the same key and agent: the provider says so. It cannot
  # price the child, so there is no edge, but it can carry the session and
  # the thread (`previous_response_bridge`), which is what a replaying
  # client's content bridge would have done.
  #
  # Another agent's request is a subagent forked from that response: the
  # same conversation, as a content bridge has no agent scope either, but
  # not the same thread. It carries the session alone (`session_bridge`),
  # and the subagent's thread is its own (`Ixway.Observe.Accretion`).
  @bridging_rejections ~w(model_differs negative_delta no_usage compaction)

  defp named_detail(detail, why, parent, request) do
    detail
    |> Map.merge(%{"previous_response" => why, "previous_response_parent_id" => parent.id})
    |> then(fn detail ->
      cond do
        why in @bridging_rejections -> Map.put(detail, "previous_response_bridge", parent.id)
        why == "agent_differs" -> Map.put(detail, "session_bridge", parent.id)
        true -> detail
      end
    end)
    |> with_history(why, parent, request)
    |> with_walk(request)
  end

  # Why a smaller prompt was not walked up its chain, when an ancestor fit
  # by size but the cache said its prompt no longer led the child's.
  defp with_walk(detail, %{named_walk: why}) when is_binary(why),
    do: Map.put(detail, "previous_response_walk", why)

  defp with_walk(detail, _request), do: detail

  # The chain a continuation charged its whole prompt re-read, for
  # attribution to spread that charge over (see the moduledoc). A compaction
  # replaced it. Another agent's request bridges only the session, but a
  # subagent forked from it re-read that chain all the same.
  @history_rejections (@bridging_rejections -- ["compaction"]) ++ ["agent_differs"]

  # Not for a compaction (it replaced that chain) or a translated reply
  # (its backend never received it), and the chain stops before a
  # compaction up it, which replaced everything older.
  defp with_history(detail, why, parent, request) when why in @history_rejections do
    if request[:request_class] == "compaction" or translated?(request) do
      detail
    else
      history =
        Map.get_lazy(request, :named_chain, fn -> named_chain(parent.id, request) end)
        |> Enum.take_while(&(&1.request_class != "compaction"))
        |> Enum.map(& &1.id)
        |> Enum.reverse()

      Map.put(detail, "previous_response_history", history)
    end
  end

  defp with_history(detail, _why, _parent, _request), do: detail

  # A Responses reply Ixway minted on a translated route.
  defp translated?(%{served_response_id: "resp_ixway_" <> _id}), do: true
  defp translated?(_request), do: false

  defp via_detail([]), do: %{}

  defp via_detail(via),
    do: %{"previous_response_via" => via, "previous_response_parent_id" => List.last(via)}

  # A request that resends its history as `item_reference`s to the stored
  # output items names no response, but each reference names an item a
  # response returned. Content links such a request as it links any replay,
  # since everything but the references is resent: this is only asked
  # when content found no parent, and the named response found no bridge.
  #
  # The last reference names the latest earlier response the request
  # carries. The request that produced it is the conversation, on the
  # provider's word, so it carries the session (`session_bridge`), as a
  # replayed reply would through `Ixway.Observe.ContentBridge`; a reference
  # is too small to match one. It never prices the request: the request
  # resent its history, so its break is a break, diagnosed against the
  # request it continues rather than whichever request ran last on the key,
  # and its thread continues that request's (ADR-0282). Another agent's
  # request carries the session alone, as for a named response.
  defp with_referenced_item(%{parent_id: id} = edge, _request) when is_binary(id), do: edge

  defp with_referenced_item(%{detail: detail} = edge, _request)
       when is_map_key(detail, "previous_response_bridge") or is_map_key(detail, "session_bridge"),
       do: edge

  defp with_referenced_item(edge, %{item_reference_id: id} = request) when is_binary(id) do
    agent = request[:agent_id]

    case referenced_parent(request) do
      nil ->
        %{edge | detail: Map.put(edge.detail, "item_reference", "unresolved")}

      %{agent_id: ^agent} = parent ->
        edge
        |> rediagnose(request, parent)
        |> then(&%{&1 | detail: referenced_detail(&1.detail, "bridged", parent)})

      parent ->
        %{edge | detail: referenced_detail(edge.detail, "agent_differs", parent)}
    end
  end

  defp with_referenced_item(edge, _request), do: edge

  defp referenced_detail(detail, outcome, parent) do
    Map.merge(detail, %{
      "item_reference" => outcome,
      "item_reference_parent_id" => parent.id,
      "session_bridge" => parent.id
    })
  end

  # The break against the request the reference names. A compaction keeps
  # its own reason and has no thread to continue, so it keeps its detail.
  defp rediagnose(%{break: :compaction} = edge, _request, _parent), do: edge

  defp rediagnose(edge, request, parent) do
    {reason, detail} = diagnose_against(request, parent)
    kept = Map.drop(edge.detail, ~w(reference_id reason from to))
    %{edge | break: reason, detail: Map.merge(kept, detail)}
  end

  @doc """
  The request that produced the output item a Responses request referenced
  last (`item_reference_id`), or nil.

  Scoped to the same virtual key before anything else, for the reason
  `response_parent/1` is: an item id is the provider's, and the same
  provider account behind two keys must not join two tenants'
  conversations.
  """
  @spec referenced_parent(request :: map()) :: map() | nil
  def referenced_parent(%{item_reference_id: id} = request) when is_binary(id) do
    # The containment test alone, fenced by `OFFSET 0`, so the GIN index
    # answers it and the key, time and order apply to the handful of rows
    # holding the id. Unfenced, Postgres cannot estimate `@>` on an id that
    # is in one row, guesses a fixed fraction of the table, and prefers to
    # walk the key's requests newest first under the `LIMIT 1`, testing each
    # row: for an id no request returned, every request on the key.
    holders =
      from(r in "gateway_requests",
        where: fragment("? @> ARRAY[?]::text[]", r.served_item_ids, ^id),
        where: not is_nil(r.served_item_ids),
        where: r.ingress_dialect == "responses",
        offset: 0,
        select: %{
          id: r.id,
          virtual_key_id: r.virtual_key_id,
          requested_at: r.requested_at,
          chain_seq: r.chain_seq,
          agent_id: r.agent_id,
          resolved_model: r.resolved_model,
          tools_fingerprint: r.tools_fingerprint,
          system_fingerprint: r.system_fingerprint
        }
      )

    from(r in subquery(holders),
      where: r.requested_at < ^request.requested_at,
      where: r.id != ^dump_id(request.id),
      order_by: [desc: r.requested_at, desc: r.chain_seq],
      limit: 1,
      select: %{
        id: type(r.id, Ecto.UUID),
        agent_id: r.agent_id,
        resolved_model: r.resolved_model,
        tools_fingerprint: r.tools_fingerprint,
        system_fingerprint: r.system_fingerprint
      }
    )
    |> scope_key(request[:virtual_key_id])
    |> Repo.one()
  end

  def referenced_parent(_request), do: nil

  @doc """
  The request a Responses continuation names as its parent.

  `:none` when the request names none; `:unresolved` when no earlier
  Responses request on the same virtual key served that id;
  `{:reject, why, parent, request}` when one did but fails a gate; and
  `{:ok, parent, delta, via}` otherwise. `via` is empty when the named
  request is the parent. When its prompt is larger than the child's, the
  parent is the nearest ancestor up the named chain whose prompt fits, and
  `via` lists the requests between it and the child, oldest first. Scoped to the key before anything else,
  as the content scan is: a response id is the provider's, and the same
  provider account behind two keys must not let one tenant's request join
  another's thread.
  """
  @spec response_parent(request :: map()) ::
          :none
          | :unresolved
          | {:reject, String.t(), map(), map()}
          | {:ok, map(), non_neg_integer(), [Ecto.UUID.t()]}
  def response_parent(%{previous_response_id: id} = request) when is_binary(id) do
    from(r in "gateway_requests",
      where: r.served_response_id == ^id,
      where: r.ingress_dialect == "responses",
      where: r.requested_at < ^request.requested_at,
      where: r.id != ^dump_id(request.id),
      order_by: [desc: r.requested_at, desc: r.chain_seq],
      limit: 1,
      select: %{
        id: type(r.id, Ecto.UUID),
        agent_id: r.agent_id,
        resolved_model: r.resolved_model,
        total_input_tokens: r.total_input_tokens
      }
    )
    |> scope_key(request[:virtual_key_id])
    |> Repo.one()
    |> case do
      nil -> :unresolved
      parent -> response_verdict(parent, request)
    end
  end

  def response_parent(_request), do: :none

  # The content scan's gates, in its order. A subagent's request is not its
  # parent's turn even when it names the parent's response, and a prompt
  # whose size is unknown or larger than the child's cannot be differenced.
  defp response_verdict(parent, request) do
    cond do
      parent.agent_id != request[:agent_id] ->
        {:reject, "agent_differs", parent, request}

      # A compaction replaces the history it continues; it stays a
      # compaction root, as on the content path.
      request[:request_class] == "compaction" ->
        {:reject, "compaction", parent, request}

      is_nil(parent.total_input_tokens) ->
        {:reject, "no_usage", parent, request}

      parent.resolved_model != request[:resolved_model] ->
        {:reject, "model_differs", parent, request}

      # A reply Ixway translated went to a backend that received only the
      # new turn and stored nothing, so the chain it named was never
      # re-read: nothing to walk, nothing to spread. Rows settled before
      # stored state was kept to native backends.
      request.total_input_tokens < parent.total_input_tokens and translated?(request) ->
        {:reject, "negative_delta", parent, Map.put(request, :named_chain, [])}

      request.total_input_tokens < parent.total_input_tokens ->
        fitting_ancestor(parent, request)

      true ->
        {:ok, parent, request.total_input_tokens - parent.total_input_tokens, []}
    end
  end

  # The content scan's answer to a negative delta, on the named chain: skip
  # the request and keep going. The nearest ancestor whose prompt the
  # child's covers is the parent, under the gates above; the walk stops at
  # one it cannot difference. The chain read here is kept on the request,
  # so a bridge's history reuses it rather than reading it again.
  defp fitting_ancestor(parent, request) do
    # The named row itself heads the chain. Empty only if it was pruned
    # since `response_parent/1` read it, and then nothing above it fits.
    chain = named_chain(parent.id, request)

    chain
    |> walkable_ancestors()
    |> Enum.reduce_while({:none, [parent.id]}, fn ancestor, {:none, via} ->
      case walk_step(ancestor, request) do
        :stop -> {:halt, {:none, via}}
        :fits -> {:halt, {:ok, ancestor, via}}
        :larger -> {:cont, {:none, [ancestor.id | via]}}
      end
    end)
    |> case do
      {:ok, ancestor, via} ->
        if prefix_survived?(ancestor, request),
          do: {:ok, ancestor, request.total_input_tokens - ancestor.total_input_tokens, via},
          else: walk_rejected(parent, request, chain, "cache_short")

      {:none, _via} ->
        walk_rejected(parent, request, chain, nil)
    end
  end

  # The chain above the named request. A named compaction replaced
  # everything above it, and a pruned named row leaves nothing.
  defp walkable_ancestors([%{request_class: "compaction"} | _rest]), do: []
  defp walkable_ancestors([_named | rest]), do: rest
  defp walkable_ancestors([]), do: []

  # One ancestor up the walk: one it cannot difference (another agent, a
  # compaction that replaced what came before, another model, an unknown
  # prompt size) stops it.
  defp walk_step(ancestor, request) do
    cond do
      ancestor.agent_id != request[:agent_id] -> :stop
      ancestor.request_class == "compaction" -> :stop
      ancestor.resolved_model != request[:resolved_model] -> :stop
      is_nil(ancestor.total_input_tokens) -> :stop
      ancestor.total_input_tokens <= request.total_input_tokens -> :fits
      true -> :larger
    end
  end

  defp walk_rejected(parent, request, chain, why) do
    request = request |> Map.put(:named_chain, chain) |> Map.put(:named_walk, why)
    {:reject, "negative_delta", parent, request}
  end

  # The fit is by size alone, so the provider's cache is the evidence that
  # the ancestor's prompt is still the front of the child's. Reasoning
  # dropped at a user turn changes the prompt only after the turn's first
  # request, so the child reads most of a fitting ancestor's prompt from
  # cache. Truncation removes the start of the conversation and compaction
  # replaces it, so the child reads little beyond its instructions and
  # tools. Below half the ancestor's prompt, the walk is skipped and the
  # child keeps its whole-prompt charge, spread over its history.
  #
  # Judged only where the cache could have answered: a prompt below the
  # provider's smallest cacheable prefix (1,024 tokens on OpenAI) is never
  # cached, and unreported cache reads are no evidence either way. A cache
  # gone cold over a long pause also skips the walk; that is the charge
  # the child had before the walk existed.
  @min_cacheable_prompt 1024

  defp prefix_survived?(ancestor, request) do
    case request[:cache_read_tokens] do
      read when is_integer(read) and ancestor.total_input_tokens >= @min_cacheable_prompt ->
        read * 2 >= ancestor.total_input_tokens

      _unjudged ->
        true
    end
  end

  @doc """
  The named request `named_id` and the requests up its chain, nearest first:
  each one's `previous_response_id`, resolved as `response_parent/1`
  resolves the child's, on the child's virtual key. Bounded at
  #{@max_named_ancestors} requests beyond the named one, in one recursive
  query; settlement writes every column it reads, so the answer does not
  depend on derive order. Empty when the named request is gone.
  """
  @spec named_chain(named_id :: Ecto.UUID.t(), request :: map()) :: [map()]
  def named_chain(named_id, request) do
    %{rows: rows} =
      case request[:virtual_key_id] do
        nil -> Repo.query!(@named_chain_keyless, [dump_id(named_id), @max_named_ancestors])
        key -> Repo.query!(@named_chain, [dump_id(named_id), @max_named_ancestors, dump_id(key)])
      end

    for [id, agent_id, model, total, class] <- rows do
      %{
        id: Ecto.UUID.load!(id),
        agent_id: agent_id,
        resolved_model: model,
        total_input_tokens: total,
        request_class: class
      }
    end
  end

  # The exact path first: an earlier request whose whole visible sequence is a
  # proper prefix of this one's, found by its chained sequence hash in one
  # index probe. The candidate scan below remains for rows settled before
  # that hash existed, and only for them.
  #
  # The scan alone stopped working at scale. It read the 50 most recent
  # requests sharing this one's first block, and every session of a harness
  # shares its first block — the first tool definition — so past a few dozen
  # concurrent sessions on a key the true parent was no longer among them:
  # 72-81% of turns became spurious roots in the load lane, each
  # re-charging its whole prompt and fragmenting its session.
  defp parent(request, current) do
    case exact(request, current) do
      {:ok, _parent, _delta} = found ->
        found

      {:none, exact_rejected} ->
        case request |> candidates(legacy_only: true) |> select_parent(request, current) do
          {:ok, _parent, _delta} = found -> found
          {:none, legacy_rejected} -> {:none, exact_rejected ++ legacy_rejected}
        end
    end
  end

  # Longest prefix first, then most recent — the nearest ancestor. In a
  # linear session that is the request the scan's most-recent-first order
  # found; where a retry or a branch left several prefixes, the longest one is
  # the smallest delta and the one the conversation actually extends. The hash
  # equality is the strict-prefix check (a proper prefix is shorter by
  # construction), so only the model and delta gates remain.
  defp exact(_request, current) when length(current) < 2, do: {:none, []}

  defp exact(request, current) do
    prefixes = current |> Blocks.sequence_hashes() |> Enum.drop(-1)
    since = DateTime.add(request.requested_at, -@idle_window_seconds, :second)

    from(r in "gateway_requests",
      where: r.visible_sequence_hash in type(^prefixes, {:array, :binary}),
      where: r.requested_at < ^request.requested_at,
      where: r.requested_at >= ^since,
      where: not is_nil(r.total_input_tokens),
      where: r.id != ^dump_id(request.id),
      order_by: [desc: r.prefix_visible_block_count, desc: r.requested_at, desc: r.chain_seq],
      limit: @max_candidates,
      select: %{
        id: type(r.id, Ecto.UUID),
        agent_id: r.agent_id,
        resolved_model: r.resolved_model,
        total_input_tokens: r.total_input_tokens,
        prefix_visible_block_count: r.prefix_visible_block_count,
        requested_at: r.requested_at
      }
    )
    |> scope_key(request[:virtual_key_id])
    |> scope_agent(request[:agent_id])
    # Planned with its values, every time. A cached generic plan cannot see
    # that one sequence hash names a handful of rows, and prices the
    # parameterized `requested_at` window at 0.5% of the table instead; under
    # the load lane it chose that index and scanned the whole
    # window — 5,000 rows, 12 ms — where the covering index answers in 0.4 ms
    # (ADR-0143). Planning costs ~0.3 ms, once per derived request.
    |> Repo.all(prepare: :unnamed)
    |> Enum.reduce_while({:none, []}, fn candidate, {:none, rejected} ->
      case exact_verdict(candidate, request) do
        {:ok, delta} -> {:halt, {:ok, candidate, delta}}
        {:reject, why} -> {:cont, {:none, [%{"id" => candidate.id, "why" => why} | rejected]}}
      end
    end)
    |> case do
      {:none, rejected} -> {:none, Enum.reverse(rejected)}
      found -> found
    end
  end

  defp exact_verdict(candidate, request) do
    if candidate.resolved_model == request[:resolved_model],
      do: delta_verdict(request.total_input_tokens - candidate.total_input_tokens),
      else: {:reject, "model_differs"}
  end

  @doc """
  Whether this request can participate in the graph at all.

  Requires a walked block sequence and a known prompt size. Absent usage is
  UNPRICED, not zero, and an unknown prompt size cannot be
  differenced in either direction.
  """
  @spec eligible?(request :: map()) :: boolean()
  def eligible?(request) do
    not is_nil(request[:first_block_hash]) and not is_nil(request[:total_input_tokens])
  end

  @doc """
  Earlier requests that could plausibly be this one's parent, most recent first.

  Partitioned on `(virtual_key_id, first_block_hash)`: every request in a
  conversation shares its first block, which narrows the scan enormously and
  makes cross-tenant collision structurally impossible — the exact failure mode
  of a content-only hash.
  """
  @spec candidates(request :: map(), opts :: keyword()) :: [map()]
  def candidates(request, opts \\ []) do
    window = Keyword.get(opts, :idle_window_seconds, @idle_window_seconds)
    since = DateTime.add(request.requested_at, -window, :second)
    legacy_only? = Keyword.get(opts, :legacy_only, false)

    from(r in "gateway_requests",
      where: r.first_block_hash == ^request.first_block_hash,
      where: r.requested_at < ^request.requested_at,
      where: r.requested_at >= ^since,
      where: not is_nil(r.total_input_tokens),
      where: r.id != ^dump_id(request.id),
      order_by: [desc: r.requested_at, desc: r.chain_seq],
      limit: ^Keyword.get(opts, :limit, @max_candidates),
      select: %{
        id: type(r.id, Ecto.UUID),
        agent_id: r.agent_id,
        resolved_model: r.resolved_model,
        total_input_tokens: r.total_input_tokens,
        prefix_visible_block_count: r.prefix_visible_block_count,
        requested_at: r.requested_at
      }
    )
    |> scope_key(request[:virtual_key_id])
    |> scope_agent(request[:agent_id])
    |> legacy_scope(legacy_only?)
    |> Repo.all()
  end

  # Rows with a sequence hash were already considered by the exact probe. A
  # literal predicate rather than a parameter, so the planner can prove the
  # partial index that holds only the rest.
  defp legacy_scope(query, true), do: where(query, [r], is_nil(r.visible_sequence_hash))
  defp legacy_scope(query, false), do: query

  @doc """
  Whether `candidate` is a strict prefix of `current`.

  Strict: a candidate equal in length to the child is not a parent, it is the
  same prompt. Both sequences arrive thinking-stripped, because
  `context_management`'s `clear_thinking` legitimately removes those blocks
  from replayed history.
  """
  @spec strict_prefix?(candidate :: [binary()], current :: [binary()]) :: boolean()
  def strict_prefix?([], _current), do: false

  def strict_prefix?(candidate, current) when length(candidate) >= length(current), do: false

  def strict_prefix?(candidate, current) do
    Enum.zip(candidate, current) |> Enum.all?(fn {a, b} -> a == b end)
  end

  @doc """
  The thinking-stripped hash sequence for a request, in position order.
  """
  @spec visible_sequence(request_id :: Ecto.UUID.t()) :: [binary()]
  def visible_sequence(request_id) do
    # The input reconstruction (ADR-0146), never the raw rows: a request
    # stores only what its base does not supply, and an output block is not
    # part of the prompt this request paid for — letting one into the
    # sequence stops every request being a strict prefix of the next, which
    # collapses the whole graph to roots and re-charges every prompt in full.
    request_id
    |> Sequence.input_query()
    |> where([v], v.prefix_visible)
    |> select([v], v.block_hash)
    |> Repo.all()
  end

  @doc """
  Why this request has no parent.

  The enum is what the UI labels and what the waste report prices, so
  the order is precedence, not preference: a compaction that also changed its
  toolset is a compaction.
  """
  @spec diagnose(request :: map()) :: {break_reason(), map()}
  def diagnose(request) do
    case reference(request) do
      nil ->
        if compaction?(request),
          do: {:compaction, root_detail(request)},
          else: {:root, root_detail(request)}

      reference ->
        diagnose_against(request, reference)
    end
  end

  # Why this request does not extend `reference`, in the precedence
  # `diagnose/1` states.
  defp diagnose_against(request, reference) do
    detail = %{"reference_id" => reference.id}

    cond do
      # First, because it *is* the precedence the docstring states and
      # because it explains the break rather than describing a symptom: a
      # compaction replaces the history wholesale, so of course nothing
      # prefix-extends and of course the system block moved. Diagnosed as
      # `system_change` it reads as a context rebuild that never happened.
      #
      # `:compaction` was declared in the type and assigned nowhere — the
      # classifier's verdict simply never reached this function, so one of
      # the five documented reasons was unreachable and the UI's label for
      # it was dead code.
      compaction?(request) ->
        {:compaction, Map.put(detail, "reason", "history replaced by a summary")}

      reference.resolved_model != request[:resolved_model] ->
        {:model_switch,
         Map.merge(detail, %{
           "from" => reference.resolved_model,
           "to" => request[:resolved_model]
         })}

      reference.tools_fingerprint != request[:tools_fingerprint] ->
        {:tools_change, detail}

      reference.system_fingerprint != request[:system_fingerprint] ->
        {:system_change, detail}

      true ->
        {:root, Map.put(detail, "reason", "no strict prefix despite matching context")}
    end
  end

  # A compaction with no earlier request to compare against is still a
  # compaction — the reason is a property of this request, not of the pair.
  defp root_detail(request) do
    if compaction?(request) do
      %{"reason" => "history replaced by a summary"}
    else
      %{"reason" => "no earlier request in this partition"}
    end
  end

  defp compaction?(request), do: request[:request_class] == "compaction"

  @doc """
  The most recent earlier request to diagnose a break against, in two tiers.

  **Tier 1 is the request's own partition** — same `first_block_hash`. This is
  the like-for-like comparison, and it is what makes the diagnosis useful: a
  utility one-shot compared against the previous utility one-shot says
  something, whereas comparing it against the main loop's 90-tool request says
  only "the toolset changed", which is true and worthless.

  **Tier 2 is any earlier same-agent request**, because a break is very often
  precisely a request whose first block changed — diagnosing that against
  nothing in its own partition would report `root` for every context rebuild.

  Either tier requires a reference that **carried usage**. Diagnosing a break
  against a request whose prompt size we never learned is diagnosing against
  noise: it is what makes an opening request look like a `model_switch` from a
  quota probe that happened to run on a different model.
  """
  @spec reference(request :: map()) :: map() | nil
  def reference(request) do
    reference_in_partition(request) || reference_anywhere(request)
  end

  defp reference_in_partition(request) do
    request
    |> reference_query()
    |> where([r], r.first_block_hash == ^request.first_block_hash)
    |> Repo.one()
  end

  defp reference_anywhere(request), do: request |> reference_query() |> Repo.one()

  defp reference_query(request) do
    since = DateTime.add(request.requested_at, -@idle_window_seconds, :second)

    from(r in "gateway_requests",
      where: r.requested_at < ^request.requested_at,
      where: r.requested_at >= ^since,
      where: not is_nil(r.first_block_hash),
      where: not is_nil(r.total_input_tokens),
      where: r.id != ^dump_id(request.id),
      order_by: [desc: r.requested_at, desc: r.chain_seq],
      limit: 1,
      select: %{
        id: type(r.id, Ecto.UUID),
        resolved_model: r.resolved_model,
        tools_fingerprint: r.tools_fingerprint,
        system_fingerprint: r.system_fingerprint
      }
    )
    |> scope_key(request[:virtual_key_id])
    |> scope_agent(request[:agent_id])
  end

  defp select_parent(candidates, request, current) do
    # Prepend and reverse. `rejected ++ [entry]` walked the whole accumulator
    # per candidate, which is quadratic in a list that runs to @max_candidates
    # and is persisted verbatim into `prefix_break_detail`.
    result =
      Enum.reduce_while(candidates, {:none, []}, fn candidate, {:none, rejected} ->
        case verdict(candidate, request, current) do
          {:ok, delta} -> {:halt, {:ok, candidate, delta}}
          {:reject, why} -> {:cont, {:none, [%{"id" => candidate.id, "why" => why} | rejected]}}
        end
      end)

    case result do
      {:none, rejected} ->
        # Scanning to the cap and finding nothing is not the same as there
        # being nothing — the true parent may be one row past the limit, which
        # makes this request a spurious root and re-charges its whole prompt.
        # Nothing distinguished the two, so the failure looked like normal
        # data. Say so, loudly enough to be counted.
        if length(rejected) >= @max_candidates do
          :telemetry.execute(
            [:ixway, :observe, :prefix_candidates_exhausted],
            %{count: 1},
            %{request_id: request.id, scanned: length(rejected)}
          )
        end

        {:none, Enum.reverse(rejected)}

      selected ->
        selected
    end
  end

  defp verdict(candidate, request, current) do
    case reject_reason(candidate, request, current) do
      nil -> delta_verdict(request.total_input_tokens - candidate.total_input_tokens)
      why -> {:reject, why}
    end
  end

  # On a verified strict prefix a negative delta cannot come from content, so
  # it is a fact about that candidate's usage record. Skip it and keep
  # scanning rather than declare the request a root — a root re-charges the
  # entire prompt.
  defp delta_verdict(delta) when delta < 0, do: {:reject, "negative_delta"}
  defp delta_verdict(delta), do: {:ok, delta}

  defp reject_reason(candidate, request, current) do
    cond do
      candidate.resolved_model != request[:resolved_model] ->
        "model_differs"

      candidate.prefix_visible_block_count >= length(current) ->
        # Cheap pre-filter on the count before fetching the candidate's blocks.
        "not_shorter"

      true ->
        prefix_reject_reason(visible_sequence(candidate.id), current)
    end
  end

  # Distinguishes a genuine divergence from the known false one: Claude
  # Code before v2.1.181 put a *volatile* attribution block at `system[0]`
  # that changed on every request, so every request fails strict-prefix at
  # exactly one position, becomes a spurious root, and re-charges its whole
  # prompt — while the break diagnoses as `system_change`, a context rebuild
  # that never happened.
  #
  # This reports rather than tolerates. Accepting a one-block mismatch as a
  # prefix would also accept a genuinely edited message, which is a real
  # divergence the graph must not paper over. Naming the signature makes the
  # pattern countable, so an operator seeing it across a whole deployment can
  # tell it apart from ordinary churn — and it is the evidence any future
  # decision to tolerate it would have to rest on.
  defp prefix_reject_reason(candidate_seq, current) do
    cond do
      strict_prefix?(candidate_seq, current) ->
        nil

      volatile_lead?(candidate_seq, current) ->
        :telemetry.execute(
          [:ixway, :observe, :volatile_leading_block],
          %{count: 1},
          %{}
        )

        "not_a_prefix_single_block"

      true ->
        "not_a_prefix"
    end
  end

  defp volatile_lead?([], _current), do: false

  defp volatile_lead?(candidate, current) when length(candidate) >= length(current), do: false

  defp volatile_lead?(candidate, current) do
    candidate
    |> Enum.zip(current)
    |> Enum.count(fn {a, b} -> a != b end)
    |> Kernel.==(1)
  end

  # Subagent branches and retries each get their own chain: a subagent's
  # history is not an extension of its parent's.
  defp scope_agent(query, nil), do: where(query, [r], is_nil(r.agent_id))
  defp scope_agent(query, agent_id), do: where(query, [r], r.agent_id == ^agent_id)

  defp scope_key(query, nil), do: where(query, [r], is_nil(r.virtual_key_id))

  defp scope_key(query, key_id) do
    where(query, [r], r.virtual_key_id == ^Ecto.UUID.dump!(to_string(key_id)))
  end

  defp dump_id(<<_::binary-16>> = raw), do: raw
  defp dump_id(id) when is_binary(id), do: Ecto.UUID.dump!(id)
end
