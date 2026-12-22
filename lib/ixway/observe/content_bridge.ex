defmodule Ixway.Observe.ContentBridge do
  @moduledoc """
  Stitching a conversation across a prefix break, from content rather than
  from the client's word.

  The original derivation left this open and named the mechanism exactly
  (ADR-0007): a
  compaction's *output* becomes the next request's *input*, so the summary is a
  block both sides sent. The same is true of an ordinary toolset change — the
  prefix chain breaks because the tool definitions moved, while the previous
  turn's assistant reply is still sitting in the new prompt. Both were
  deriveable and neither was derived, so identity fell back to the asserted
  header at every break.

  ## The evidence

  A request that prefix-extends nothing is compared against the **output**
  blocks of earlier requests on the same virtual key. Blocks are
  content-addressed, so a match is byte equality on content neither side had to
  describe.

  Two filters keep that from being a coincidence:

  * **Size.** A block must clear `min_bridge_chars/0`. "Okay", "Done" and an
    empty tool result are byte-identical across unrelated conversations all day.
  * **Direction.** Only *output* blocks of the candidate are considered. An
    input-side match is what the prefix graph already does properly, with
    ordering and position; matching input to input here would re-answer a
    question that has a better answer, and would happily match two conversations
    that merely share a system prompt.

  Candidates rank by the total size of what they share, so a compaction summary
  outranks a one-line reply that happened to recur.

  ## Why this ignores the idle boundary

  `Ixway.Observe.Identity`'s idle boundary exists because an asserted key names
  a *sequence* of conversations — a terminal that never restarts keeps
  asserting the same id across unrelated work, and nothing in the header can
  tell those apart. Content can. A shared block is evidence about *this*
  conversation regardless of how long the gap was, which is why a prefix-parent
  join has never been subject to the boundary either. Content bridging is the
  same kind of evidence and gets the same treatment.

  ## Order independence

  Like the prefix scan, this reads only columns written at **settlement** —
  block rows and `requested_at` — never the candidate's derived session.
  Reading derived state here would make the answer depend on whatever order the
  derive queue happened to run in, which is exactly the trap accretion hit
  earlier. The caller ensures the matched parent is derived and then reads
  its session, the same way it already does for a prefix parent.

  ## The constraint that decides what this can reach

  A block's hash covers its **section and role**, not only its text
  (`Ixway.Observe.Blocks.hash/3`), and `walk_response/1` hashes a response as
  `(:messages, "assistant", …)` precisely so that a reply and its replayed copy
  are one row. The consequence is sharp: **a response bridges only when the
  client replays it as an assistant message.**

  That covers the case this actually fires on — a toolset or system-prompt
  change that breaks the prefix while the previous turn is still sitting in the
  history. It does *not* cover a compaction whose summary the client re-sends
  wrapped in a **user** message, which is what Claude Code does: the wrapper
  makes it different content in a different role, and no content-addressed
  scheme can match it without matching on substrings, which would trade a
  precise signal for a fuzzy one. Measured on a day of real traffic this
  fires on 5 of 163 prefix roots — real, and much narrower than
  ADR-0007's framing implies.

  ## What it is not

  It is not a proof in the sense `inherited` is. A strict prefix extension is
  a total ordering over a hash sequence; this is a set intersection, and a
  client that replays an old summary into a genuinely new conversation would be
  bridged to the old one. That is why the resolution is recorded as its own
  method (`content_bridged`) with its evidence, rather than being folded in
  with the prefix path: a number nobody can check is worse than no number, and
  this one can be checked.
  """

  import Ecto.Query

  alias Ixway.Operator.Settings
  alias Ixway.Repo

  # Long enough that a match is about *this* conversation. A compaction summary
  # runs to thousands of characters; the acknowledgements and empty tool
  # results that recur across unrelated sessions do not come close. Config, not
  # a constant, for the reason `Identity`'s idle boundary is: it is a guess
  # about content ixway has only measured on one corpus.
  @type match :: %{
          parent_id: Ecto.UUID.t(),
          shared_blocks: pos_integer(),
          shared_chars: pos_integer()
        }

  @doc "The smallest block that may carry a bridge on its own."
  @spec min_bridge_chars() :: pos_integer()
  def min_bridge_chars, do: Settings.value!("sessions.min_bridge_chars")

  @doc """
  The earlier request whose response this one is carrying, if any.

  `request` needs `:id`, `:requested_at` and `:virtual_key_id`. Returns nil
  when nothing substantial is shared — which is the common and correct outcome
  at a genuine conversation start.
  """
  @spec find(request :: map()) :: match() | nil
  def find(%{id: id, requested_at: requested_at} = request) do
    min_chars = min_bridge_chars()

    Repo.one(
      # The child's input reconstruction (ADR-0146), and the parent's output
      # rows, which a request always stores whole.
      from child in "request_input_blocks",
        join: parent in "request_blocks",
        on: parent.block_hash == child.block_hash and parent.direction == "output",
        join: block in "content_blocks",
        on: block.hash == child.block_hash,
        join: source in "gateway_requests",
        on: source.id == parent.gateway_request_id,
        where: child.gateway_request_id == type(^id, :binary_id),
        # Only a replayed reply can carry a bridge: a response is hashed as an
        # assistant message, and a block's hash covers its section and role.
        # Saying so up front is what keeps this bounded. Probing every input
        # block — the tool definitions and system prompt among them, shared by
        # every request a harness ever sent — returned a row per historical
        # request and filtered afterwards, which made this one query 83% of
        # Postgres time in the load lane. Restricted, it probes the
        # few replies the child carries, through the output-only index.
        where: child.section == "messages",
        where: block.role == "assistant",
        where: parent.gateway_request_id != type(^id, :binary_id),
        where: source.requested_at < ^requested_at,
        where: block.char_len >= ^min_chars,
        where: ^key_scope(request[:virtual_key_id]),
        group_by: parent.gateway_request_id,
        # Biggest shared payload wins: a compaction summary outranks a reply
        # that happened to recur. The request id breaks ties deterministically
        # so a re-derivation cannot pick differently from the same data.
        order_by: [
          desc: sum(block.char_len),
          desc: count(child.block_hash),
          asc: parent.gateway_request_id
        ],
        limit: 1,
        select: %{
          parent_id: type(parent.gateway_request_id, Ecto.UUID),
          shared_blocks: count(child.block_hash),
          shared_chars: sum(block.char_len)
        }
    )
    |> normalize()
  end

  def find(_request), do: nil

  defp normalize(nil), do: nil

  defp normalize(match) do
    %{match | shared_chars: to_integer(match.shared_chars)}
  end

  # A request with no key bridges only to other keyless requests. Two tenants
  # cannot share a conversation, and a NULL that matched everything would let
  # them.
  defp key_scope(nil), do: dynamic([_c, _p, _b, source], is_nil(source.virtual_key_id))

  defp key_scope(key_id) do
    dynamic(
      [_c, _p, _b, source],
      source.virtual_key_id == type(^key_id, :binary_id)
    )
  end

  defp to_integer(nil), do: 0
  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(%Decimal{} = value), do: Decimal.to_integer(value)
end
