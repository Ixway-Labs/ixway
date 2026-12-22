defmodule Ixway.Observe.Repetition do
  @moduledoc """
  Work an agent did twice, and work two agents did once each.

  `Ixway.Observe.Waste` prices what the provider charged; this counts what the
  charge bought twice. Both are token waste, and this half is invisible in the
  ledger because a duplicated call is billed exactly like a novel one.

  ## Why this needs `content_blocks.call_sha256`

  A provider mints a fresh id per invocation and puts it inside the block, so
  the same command run twice is two content hashes — correctly, since they
  were two sends. `call_sha256` is the same content without that id (see
  `Ixway.Observe.Blocks`), and it is the only reason the question below can be
  asked at all.

  ## Two findings, and they are not the same finding

  The distinction is the whole module, because scoping it wrong turns correct
  behaviour into an accusation. On the corpus this was built against, session
  scope reported **18.5% of all tool calls as repeats** and agent scope
  reported **zero** — every one of those "repeats" was a sibling subagent
  reading a file its siblings had also read, which it had no way to avoid.

    * **`loops`** — one agent called the same thing twice and got the same
      answer, *while the first answer was still in front of it*. That last
      clause is the discriminator, and it is answered from the prefix graph
      rather than from a label: the first call's result block either is or is
      not among the input blocks of the request that carried the second call.
      If it is gone — compacted away, trimmed, never shared — asking again was
      correct and this does not count it. That test subsumes compaction,
      window trimming and every other context loss in one rule, which matters
      because `Ixway.Observe.Classify` detects compaction by phrase and says
      plainly that the reference corpus cannot validate it. A rule resting on
      that label would under-exclude exactly when it mattered.

    * **`fan_out`** — several agents in one session each made the same call.
      Nobody looped: a child starts with a fresh context and has to fetch what
      it needs. It is still duplicated spend, and an operator can act on it —
      by passing content down rather than having each child fetch it — but the
      cause and the fix are different, so it is counted separately and never
      added to the loops figure.

  ## Exact, on purpose, and first in a ladder

  Both findings are byte-exact matches. A loop whose arguments drift — the
  same test re-run with a different `--seed`, the same file re-read at a
  different line range — is not counted, and **zero loops is not evidence of
  no loops**. The near-duplicate tier belongs to `Ixway.Intel`, whose
  fingerprint and clustering machinery is already shaped for it; it would key
  off the same normalized form this hashes. The exact rung comes first because
  it cannot be wrong, and a detector that accuses a harness of looping when it
  was fanning out is worse than one that reports nothing.

  ## Counted at read time, in tokens where tokens are known

  Like `Waste.discarded/1`: the duplicated content's size comes from
  `content_blocks.token_len`, which the hourly tokenizer fills in, so
  `uncounted` names the calls whose result has not been counted yet and the
  token figure is a floor. `bytes` is always known. Nothing here is priced —
  a local count is a weight, never a price (ADR-0071).

  `resent` is the figure that matters most and is easiest to miss: a
  duplicated result does not cost its own size once, it costs its own size on
  **every subsequent turn of the session that replays it**. On the corpus
  above, 214 duplicated results were re-sent as prompt input 1,052 times.
  """

  import Ecto.Query

  alias Ixway.Gateway.Key
  alias Ixway.Observe.{ContentBlock, Message, RequestRecord, ToolCall}
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @type finding :: %{
          calls: non_neg_integer(),
          sessions: non_neg_integer(),
          tokens: non_neg_integer(),
          bytes: non_neg_integer(),
          uncounted: non_neg_integer(),
          resent: non_neg_integer(),
          resent_bytes: non_neg_integer()
        }

  @type report :: %{
          loops: finding(),
          fan_out: finding(),
          signatures: non_neg_integer(),
          max_agents: non_neg_integer(),
          examples: %{loops: [map()], fan_out: [map()]}
        }

  @empty %{calls: 0, sessions: 0, tokens: 0, bytes: 0, uncounted: 0, resent: 0, resent_bytes: 0}

  @doc """
  Duplicated work in a window, or for `/waste`'s `Ixway.Query.Filter`.

  Filters compose over the `:request` and `:key` bindings of the request that
  carried the **later** call — the turn whose tokens were spent twice, which is
  the one an operator narrowing by key, model or window means.
  """
  @spec report(filter :: Filter.t()) :: report()
  def report(%Filter{} = filter) do
    groups = Repo.all(signature_groups(filter))

    %{
      loops: finding(loop_ids(filter)),
      fan_out: finding(fan_out_ids(filter)),
      signatures: length(groups),
      max_agents: groups |> Enum.map(& &1.agents) |> Enum.max(fn -> 0 end),
      examples: %{loops: examples(loop_ids(filter)), fan_out: examples(fan_out_ids(filter))}
    }
  end

  @doc "Reports repeated work over the specified absolute time range."
  @spec report(from :: DateTime.t(), to :: DateTime.t()) :: report()
  def report(%DateTime{} = from, %DateTime{} = to) do
    report(%Filter{entity: :requests, time_range: %{window: nil, from: from, to: to}})
  end

  # Bounded evidence from the exact same scoped later-call sets as the totals.
  # No payload is read: entity drills enforce current disclosure on arrival.
  defp examples(ids) do
    Repo.all(
      from(d in subquery(ids),
        join: tc in ToolCall,
        on: tc.id == d.id,
        join: m in Message,
        on: m.id == tc.use_message_id,
        join: r in RequestRecord,
        on: r.id == m.first_request_id,
        left_join: result in ContentBlock,
        on: result.hash == tc.result_block_hash,
        order_by: [desc: r.requested_at, asc: tc.id],
        limit: 100,
        select: %{
          id: tc.id,
          session_id: tc.session_id,
          agent_id: tc.agent_id,
          tool: tc.tool_name,
          request_id: r.id,
          requested_at: r.requested_at,
          tokens: result.token_len
        }
      )
    )
  end

  ## The call set

  # One row per tool call that carries a signature, with the ordering key
  # (`messages.seq`, per agent) and the request that first carried it.
  defp calls do
    from tc in ToolCall,
      join: m in Message,
      on: m.id == tc.use_message_id,
      join: u in ContentBlock,
      on: u.hash == tc.use_block_hash,
      left_join: r in ContentBlock,
      on: r.hash == tc.result_block_hash,
      where: not is_nil(u.call_sha256) and not is_nil(m.first_request_id),
      select: %{
        id: tc.id,
        agent_id: tc.agent_id,
        session_id: tc.session_id,
        result_block_hash: tc.result_block_hash,
        use_sig: u.call_sha256,
        result_sig: r.call_sha256,
        seq: m.seq,
        request_id: m.first_request_id
      }
  end

  # Scopes a call set by the filter, through the request that carried it.
  defp scoped(query, filter) do
    from(c in subquery(query),
      join: r in RequestRecord,
      as: :request,
      on: r.id == c.request_id,
      left_join: k in Key,
      as: :key,
      on: k.id == r.virtual_key_id
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:waste))
  end

  ## Loops

  # A call is a loop when the same agent already made it, got the same answer,
  # and that answer was still among the inputs of the request carrying this
  # one. The `IS NOT DISTINCT FROM` is deliberate: two calls that both have no
  # stored result are not evidence of the same answer, and a NULL-propagating
  # `=` would silently drop them either way — this makes the choice explicit
  # and keeps it to "both unrecorded counts as matching", which only fires
  # where the *use* signatures already matched.
  defp loop_ids(filter) do
    from([c, _r, _k] in scoped(calls(), filter),
      join: prior in subquery(calls()),
      on:
        prior.agent_id == c.agent_id and prior.use_sig == c.use_sig and prior.seq < c.seq and
          fragment("? IS NOT DISTINCT FROM ?", prior.result_sig, c.result_sig),
      # The input reconstruction (ADR-0146): the prior answer may sit in the
      # rows of the request this one's sequence was built on.
      join: rb in "request_input_blocks",
      on: rb.gateway_request_id == c.request_id and rb.block_hash == prior.result_block_hash,
      distinct: true,
      select: %{id: c.id, session_id: c.session_id, result_block_hash: c.result_block_hash}
    )
  end

  ## Fan-out

  # Every call after the first in a (session, signature) group that more than
  # one agent took part in. `min`/`max` over the partition rather than a
  # distinct count, which Postgres does not implement as a window function.
  defp fan_out_ids(filter) do
    ranked =
      from([c, _r, _k] in scoped(calls(), filter),
        # `seq` orders one agent's messages, so siblings tie; the id breaks the
        # tie, or which call counts as first (and the totals) changes per read.
        windows: [sig: [partition_by: [c.session_id, c.use_sig], order_by: [c.seq, c.id]]],
        select: %{
          id: c.id,
          session_id: c.session_id,
          result_block_hash: c.result_block_hash,
          n: over(row_number(), :sig),
          first_agent: over(min(fragment("?::text", c.agent_id)), :sig),
          last_agent: over(max(fragment("?::text", c.agent_id)), :sig)
        }
      )

    from r in subquery(ranked),
      where: r.n > 1 and r.first_agent != r.last_agent,
      select: %{id: r.id, session_id: r.session_id, result_block_hash: r.result_block_hash}
  end

  defp signature_groups(filter) do
    from([c, _r, _k] in scoped(calls(), filter),
      group_by: [c.session_id, c.use_sig],
      having: count(c.id) > 1 and count(c.agent_id, :distinct) > 1,
      select: %{agents: count(c.agent_id, :distinct)}
    )
  end

  ## Sizing

  # Two aggregates over one id set: what the duplicated results cost to
  # produce, and what they went on to cost every turn that replayed them. One
  # statement materializes the set once for both.
  defp finding(ids) do
    produced =
      from d in "duplicated",
        left_join: cb in ContentBlock,
        on: cb.hash == d.result_block_hash,
        select: %{
          calls: count(d.id),
          sessions: count(d.session_id, :distinct),
          tokens: sum(cb.token_len),
          bytes: sum(cb.byte_len),
          uncounted: filter(count(d.id), is_nil(cb.token_len))
        }

    resent =
      from rb in "block_sends",
        join: d in "duplicated",
        on: rb.block_hash == d.result_block_hash,
        join: cb in ContentBlock,
        on: cb.hash == rb.block_hash,
        select: %{resent: count(rb.block_hash), resent_bytes: sum(cb.byte_len)}

    found =
      Repo.one(
        from(p in subquery(produced),
          cross_join: r in subquery(resent),
          select: %{
            calls: p.calls,
            sessions: p.sessions,
            tokens: p.tokens,
            bytes: p.bytes,
            uncounted: p.uncounted,
            resent: r.resent,
            resent_bytes: r.resent_bytes
          }
        )
        |> recursive_ctes(true)
        |> with_cte("duplicated", as: ^ids, materialized: true)
        |> with_cte("block_sends", as: ^sends())
      )

    Map.merge(@empty, %{
      calls: found.calls,
      sessions: found.sessions,
      tokens: to_integer(found.tokens),
      bytes: to_integer(found.bytes),
      uncounted: found.uncounted,
      resent: found.resent,
      resent_bytes: to_integer(found.resent_bytes)
    })
  end

  # Every send of each duplicated result: one row per request and position
  # that carried it. A request stores only what its base did not supply
  # (ADR-0146), so the rows holding a block are its first sends; every other
  # send is a sequence built on one of those, reached down the `base_id`
  # edges while the position is still inside what each one inherits.
  #
  # The seed probes the block-hash index with the duplicated hashes as one
  # array: as a join, the planner sized the set from the whole call table and
  # scanned every stored input block instead.
  defp sends do
    stored =
      from rb in "request_blocks",
        where: rb.direction == "input",
        where:
          fragment(
            "? = ANY(ARRAY(SELECT d.result_block_hash FROM duplicated d WHERE d.result_block_hash IS NOT NULL))",
            rb.block_hash
          ),
        select: %{
          request_id: rb.gateway_request_id,
          position: rb.position,
          block_hash: rb.block_hash
        }

    inherited =
      from c in "block_sends",
        join: s in "block_sequences",
        on: s.base_id == c.request_id and c.position < s.base_len,
        select: %{
          request_id: s.gateway_request_id,
          position: c.position,
          block_hash: c.block_hash
        }

    union_all(stored, ^inherited)
  end

  defp to_integer(nil), do: 0
  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(%Decimal{} = value), do: Decimal.to_integer(value)
end
