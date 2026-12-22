defmodule Ixway.Observe.Extract.CallSelection do
  @moduledoc """
  Which tool calls the sampled call-level tier labels (ADR-0030's
  locked decision 5): threshold selection, one knob set, bounded cost.

  Two policies, `extract.call_policy`, defaulting to **`all`** (ADR-0077).

  Under `all` every eligible call is selected unless an operator excluded its
  tool (`call_exclude_tools`, which takes a trailing `*` so an MCP suite is
  one entry) or it falls under a size floor (`call_min_bytes`). The
  allowlist (`call_tools`) beats the exclusion, so a suite can be excluded
  except for one tool, and an **errored call crosses either way** — a failure
  is the highest-signal thing this tier labels, and excluding a noisy tool is
  not a request to stop hearing about its failures.

  Under `sampled` a call crosses when any of three things is true: it errored;
  its tool is operator-listed (`call_tools`); or it sits in its session's top
  N calls by attributed tokens (`call_top_n`, default 3). Tokens are the
  real per-call number — the live `token_attributions` rows on the call's use
  and result blocks, the same rows the composition view's tool breakdown
  reads — never a byte proxy. A call with no attributed tokens never ranks
  into the top N (a corpus without usage selects nothing by size), but
  errored and listed calls cross regardless.

  Selection is metadata-only — hashes, flags, attribution sums — so it works
  in a no-capture deployment; whether a selected call's *content* is retained
  is the worker's decision, the same layering as turn eligibility. And the
  class rule applies to this tier verbatim: a call whose turn is excluded
  (utility/compaction unless opted in, and always ixway internal traffic)
  is never selected, whatever
  its size — the exclusion joins through `Eligibility.eligible_turns_query/0`
  so the list has one definition.

  **Which clock a policy answers on is the reason the split exists.** Under
  `all` every criterion — the tool's name, its error flag, its stored block
  sizes — is a fact about the one call, known the moment its result half
  accretes. So `settled_crossings/1` answers the whole policy and the session
  pass has nothing left to decide; `Ixway.Observe.Extract.schedule_session_calls/1`
  does not schedule one. The byte floor reads `content_blocks.byte_len`,
  written by settlement, rather than attributed tokens, precisely so that it
  stays answerable on this clock — a token floor would drag the whole policy
  back onto the session's.

  Under `sampled`, **the three criteria do not settle at the same time**,
  which is what ADR-0070 splits the scheduling on. Errored and operator-listed are facts
  about one call, final the moment its result block accretes —
  `settled_crossings/1` answers them for the calls an accretion just
  completed. The top-N is a ranking over the whole session and only stops
  moving when the session does, so `selected_calls/1` answers it once per
  settled session. Scheduling the ranking per call instead would label every
  call ever in the running top N — about `3 * ln(n)` of them across an
  `n`-call session rather than N — which is the cost bound this tier exists
  to hold.
  """

  import Ecto.Query

  alias Ixway.Observe.{ContentBlock, Message, TokenAttribution, ToolCall}
  alias Ixway.Observe.Extract.Backend.HTTP
  alias Ixway.Observe.Extract.Eligibility
  alias Ixway.Repo

  @default_top_n 3
  @default_policy "all"

  @typedoc "One selected call: what backfill enqueues and a reader asks of it."
  @type selected :: %{
          id: Ecto.UUID.t(),
          session_id: Ecto.UUID.t(),
          tool_use_id: String.t(),
          tool_name: String.t() | nil,
          is_error: boolean() | nil,
          tokens: non_neg_integer(),
          bytes: non_neg_integer()
        }

  @doc """
  The threshold-crossing calls of every eligible turn, ordered by id for a
  deterministic backfill.
  """
  @spec selected_calls() :: [selected()]
  def selected_calls, do: eligible_calls(nil) |> crossings()

  @doc """
  The same, scoped to one session — what a settled session's ranking pass
  enqueues (ADR-0070).

  The ranking is per-session already (`dominant_ids/1` groups by it), so
  scoping the population changes which calls are considered and not how they
  are ranked: a session's top N is the same list whether it is computed alone
  or alongside every other session's.
  """
  @spec selected_calls(session_id :: Ecto.UUID.t()) :: [selected()]
  def selected_calls(session_id), do: eligible_calls(session_id) |> crossings()

  @doc """
  The calls *completed* by these messages that cross a threshold needing no
  ranking — errored, or operator-listed (ADR-0070).

  A call is completed by the accretion that lands its **result** half: both
  block hashes are then known, `is_error` is set, and nothing later revises
  either. That is the whole per-call half of selection, so it can be
  scheduled the moment the call itself settles rather than waiting on the
  session.

  The class rule still joins through `Eligibility.eligible_turns_query/0`, so
  a call of an excluded turn is no more selectable here than it is above.
  """
  @spec settled_crossings(message_ids :: [Ecto.UUID.t()]) :: [Ecto.UUID.t()]
  def settled_crossings([]), do: []

  def settled_crossings(message_ids) do
    listed = listed_tools()

    Repo.all(
      from t in ToolCall,
        join: m in Message,
        on: m.id == t.use_message_id,
        where: m.turn_id in subquery(Eligibility.eligible_turns_query()),
        where: t.result_message_id in ^message_ids,
        left_join: ub in ContentBlock,
        on: ub.hash == t.use_block_hash,
        left_join: rb in ContentBlock,
        on: rb.hash == t.result_block_hash,
        select: %{
          id: type(t.id, Ecto.UUID),
          tool_name: t.tool_name,
          is_error: t.is_error,
          bytes: type(coalesce(ub.byte_len, 0) + coalesce(rb.byte_len, 0), :integer)
        }
    )
    |> Enum.filter(&crosses_without_ranking?(&1, listed))
    |> Enum.map(& &1.id)
  end

  @doc """
  Whether a call crosses on the facts of the call alone: errored, listed,
  or, under `all`, not excluded and over the size floor.

  The ephemeral tier's selection (ADR-0279). It has the call's bytes but no
  session-wide token ranking, so under `sampled` only the errored and
  listed tiers apply to traffic whose bodies are not stored.
  """
  @spec crosses_alone?(
          call :: %{
            tool_name: String.t() | nil,
            is_error: boolean() | nil,
            bytes: non_neg_integer()
          }
        ) ::
          boolean()
  def crosses_alone?(call), do: crosses_without_ranking?(call, listed_tools())

  # The half of selection that needs no session-wide ranking. Under `all` that
  # is the whole policy; under `sampled` it is the errored and listed tiers.
  defp crosses_without_ranking?(call, listed) do
    cond do
      call.is_error == true -> true
      call.tool_name in listed -> true
      ranking_policy?() -> false
      excluded?(call.tool_name) -> false
      true -> call.bytes >= min_bytes()
    end
  end

  defp crossings(calls) do
    listed = listed_tools()
    dominant = if ranking_policy?(), do: dominant_ids(calls), else: MapSet.new()

    calls
    |> Enum.filter(&(crosses_without_ranking?(&1, listed) or &1.id in dominant))
    |> Enum.sort_by(& &1.id)
  end

  @doc """
  Whether the configured policy needs the session-wide token ranking.

  Public because scheduling depends on it: under `all` every criterion is a
  fact about one call, so `Ixway.Observe.Extract.schedule_session_calls/1` has
  nothing to schedule and must not wake a per-session scan that would select
  nothing.
  """
  @spec ranking_policy?() :: boolean()
  def ranking_policy?, do: policy() == "sampled"

  defp policy, do: HTTP.config(:call_policy) || @default_policy

  defp listed_tools, do: MapSet.new(HTTP.config(:call_tools) || [])

  defp min_bytes, do: HTTP.config(:call_min_bytes) || 0

  # A trailing `*` is a prefix match and nothing else is a pattern. That is
  # enough for the case this exists for — MCP tool names are
  # `mcp__<server>__<tool>`, so one entry excludes a whole suite — and a
  # general glob would invite a `*` in the middle whose meaning nobody could
  # predict from the settings page.
  defp excluded?(tool_name) do
    HTTP.config(:call_exclude_tools)
    |> List.wrap()
    |> Enum.any?(&matches?(&1, tool_name))
  end

  defp matches?(_pattern, nil), do: false

  defp matches?(pattern, tool_name) do
    case String.split(pattern, "*") do
      [^tool_name] -> true
      [prefix, ""] -> String.starts_with?(tool_name, prefix)
      _no_match -> false
    end
  end

  # Every call whose turn survives the class rule, with its attributed
  # tokens. Attributions are scoped to the call's own agent — the same
  # content hash can recur in another thread, and that thread's tokens are
  # not this call's.
  defp eligible_calls(session_id) do
    Repo.all(
      from t in ToolCall,
        join: m in Message,
        on: m.id == t.use_message_id,
        where: m.turn_id in subquery(Eligibility.eligible_turns_query()),
        where: ^session_scope(session_id),
        left_join: a in TokenAttribution,
        on:
          a.agent_id == t.agent_id and is_nil(a.superseded_by) and
            (a.block_hash == t.use_block_hash or a.block_hash == t.result_block_hash),
        left_join: ub in ContentBlock,
        on: ub.hash == t.use_block_hash,
        left_join: rb in ContentBlock,
        on: rb.hash == t.result_block_hash,
        group_by: [
          t.id,
          t.session_id,
          t.tool_use_id,
          t.tool_name,
          t.is_error,
          ub.byte_len,
          rb.byte_len
        ],
        select: %{
          id: type(t.id, Ecto.UUID),
          session_id: type(t.session_id, Ecto.UUID),
          tool_use_id: t.tool_use_id,
          tool_name: t.tool_name,
          is_error: t.is_error,
          tokens: type(coalesce(sum(a.tokens), 0), :integer),
          bytes: type(coalesce(ub.byte_len, 0) + coalesce(rb.byte_len, 0), :integer)
        }
    )
  end

  # `true` rather than a second query shape: the scoped and unscoped
  # populations differ by one predicate, and two copies of this join is how
  # the class rule stops having one definition.
  defp session_scope(nil), do: dynamic(true)
  defp session_scope(session_id), do: dynamic([t], t.session_id == type(^session_id, Ecto.UUID))

  # The top-N token tier, per session. Ties break on the wire id — content,
  # not a row id, so the ranking is stable across reingest.
  defp dominant_ids(calls) do
    top_n = HTTP.config(:call_top_n) || @default_top_n

    calls
    |> Enum.group_by(& &1.session_id)
    |> Enum.flat_map(fn {_session_id, session_calls} ->
      session_calls
      |> Enum.filter(&(&1.tokens > 0))
      |> Enum.sort_by(&{-&1.tokens, &1.tool_use_id})
      |> Enum.take(top_n)
    end)
    |> MapSet.new(& &1.id)
  end
end
