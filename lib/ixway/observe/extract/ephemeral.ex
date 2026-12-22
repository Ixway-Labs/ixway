defmodule Ixway.Observe.Extract.Ephemeral do
  @moduledoc """
  The ephemeral retention tier: labeling from bytes in hand, in a deployment
  that writes no content down (ADR-0031, mechanism in ADR-0072).

  The stored tier reads content from Postgres. Capture-off traffic still
  accretes identities and turns, but their content is unavailable to that
  tier. This tier labels protected bytes while settlement has them in memory.

  This module is the other path. The wire protocol is stateless: every
  request replays the entire conversation, so a finished turn's bytes pass
  through the gateway again and again whether or not anything stores them.
  Labeling from those bytes needs no row, no capture, and no query for
  content.

  Opted-in utility and compaction requests use a different boundary: their
  newest input turn plus their own completed response, including bounded
  system instructions. Settlement supplies its protected, canonical blocks
  after the output walk. These digests share the stored auxiliary memo and
  anchor to the request they describe, rather than the previous turn
  (ADR-0189). Both the class permission and ephemeral permission are required.
  An isolated one-shot dropped by the single-slot supervisor has no automatic
  retry: its bytes have gone.

  ## Exactly one turn per request, and it is the one the newest boundary closed

  Offering every closed turn in a replayed history would be quadratic in a
  session — precisely the cost accretion exists to avoid. A request carrying
  turns 1..k has closed turn k-1 (turn k is the one the user just opened and
  is still moving). Turns 1..k-2 were closed by earlier requests and were
  offered then. So the rule is **the turn between the last two boundaries**:
  O(1) per request, O(n) per session, and it is exactly ADR-0031's "a new
  boundary closes the previous turn".

  It is also self-repairing without a queue. A turn missed because the
  backend was down is re-offered by the *next* request in the same turn — a
  tool-result-only user message is not a boundary, so the closed turn does
  not move while the agent loop runs — and the memo check makes every repeat
  free. A turn whose bytes never pass again stays unlabeled, which is the
  tier's accepted cost rather than a defect.

  ## And the turn its response finished (ADR-0282)

  That rule never reaches the **last** turn of a thread: nothing after it
  opens a boundary. So a request whose response asks for no tool call also
  offers the turn that response ended — the open turn's messages plus the
  reply — via `finished_turn/3`. The next request, if one comes, closes the
  same turn from the replayed bytes and memo-hits. A turn that ends mid tool
  loop is finished by nothing; the observation below describes only the work
  that was seen, without inventing an end to that turn.

  ## Observed work on a branch

  A client can replace its newest user message while a tool loop continues.
  That branch never receives a closing boundary or a final response. Each
  completed tool-calling response therefore also offers its current turn as
  **observed work**, explicitly provisional. The first anchored label of a
  turn suppresses further observed calls; a closed, finished or stored label
  replaces a provisional anchor, and an observed label never replaces a
  complete one. No digest is queued or retained for a later branch change.

  ## The memo is shared with the stored tier, except across a branch

  `closed_turn/1` builds its digest through `Blocks.canonicalize/1` — the same
  reduction settlement hashes and `Blocks.Store` writes into
  `content_blocks.content` — so for a turn one branch produced, the bytes are
  identical to what `Digest.load_turn/1` yields and the two tiers key the same
  memo entry. A deployment that turns capture on later inherits every label it
  already bought, and a mixed deployment anchors its ephemeral rows for free
  the next time the Oban worker walks the turn.

  The exception is measured rather than assumed: `load_turn/1` reads **every**
  message carrying the turn id, across every branch that extended it, while a
  client replays only the branch it kept. On the reference corpus three
  requests extend one parent, so that turn's accreted digest renders one
  assistant reply three times and its replayed digest renders it once. Such a
  turn keys twice and is labeled twice — a cost, not a defect, and each tier
  stays self-consistent (the three ephemeral offers of that turn agree with
  each other, so within this tier it is one label and two memo hits).

  ## The label, and the one row that makes it readable

  `Labeler.label_turn/2` is called with no `turn_id`, so `labeled_turns` stays
  empty and the work products it writes carry `turn_id: nil`. There is no turn
  row to anchor to, and minting one would be a claim about content nobody
  kept.

  That was the whole story for one afternoon, and it was wrong: every read
  path over `turn_insights` joins through `labeled_turns.turn_id`, so the tier
  wrote labels that were durable, memoized, and reachable from nothing —
  indistinguishable from the superseded history ADR-0035 reports as a class.
  ADR-0073 supersedes "only the label persists" with the smallest thing that
  fixes it: `LabeledRequest`, a pairing on the ledger row of the request that
  closed the turn. The row reconstructs no prompt, and pairing is exactly what
  ADR-0031 keeps in the tier below this one.

  Both a fresh label and a memo hit anchor, for ADR-0033's reason at a third
  grain: every request after the first in a turn is a memo hit, so anchoring
  only on a fresh label would leave most requests reading as unlabeled.

  Since ADR-0278 accretion mints the thread without capture too, so the
  closed turn usually does have a stored row. `anchor_turn/1` pins the label
  to it once both exist. The request anchor stays the source of truth; the
  pin is what lets readers that prefer stored turns see the label.

  Call pinning first probes for a wire pairing in its call scope. Without a
  possible pair it need not evaluate historical turn eligibility. A possible
  pair still passes the full signature, current consent/privacy and
  existing-label checks before a label is written.

  The digest never reaches Postgres and never reaches an Oban job's `args`.
  A persisted digest is ~3-4KB of real prompt text; persisting it *is*
  time-boxed content retention with a smaller unit, and an operator who
  wanted that tier should choose it by name (ADR-0031). That is also why
  there is no retry queue: a queue would have to hold the digest.

  ## Where it fires, and what bounds it

  Two steps, in two processes, for one reason. `offer/2` runs in
  `Ixway.Observe.Settlement.prepare/1` — a Broadway processor, off the request
  path (ADR-0001, ADR-0004) and off the chain-serialized writer, with the body
  already decoded for the block walk and the class already resolved — and
  builds the digest there, `N` wide. `dispatch/2` runs in
  `Ixway.Observe.Writer`'s batch side effects, because that is the first
  moment `gateway_requests.id` exists and the anchor needs one; all it does is
  `start_child`, so the single writer never waits on a backend.

  The backend call itself runs in a task under a `max_children: 1` supervisor,
  the same single-slot pacing `extract: 1` gives the Oban tier. A turn offered
  while that slot is busy is **dropped**, counted, and re-offered by the next
  request.

  ## Consent

  Its own switch (`extract.ephemeral` / `IXWAY_EXTRACT_EPHEMERAL`), on by
  default and not turned off by capture being off (ADR-0279). A summary of a
  prompt is a statement about the prompt, and an operator who disabled
  retention for compliance may consider "an LLM read the traffic and wrote
  down what it was about" to be exactly what they disabled (ADR-0031); that
  operator turns this off by name. Detector candidates and finished tool
  calls ride the same bytes and the same switch.
  """

  use Supervisor

  require Logger

  import Ecto.Query

  alias Ixway.Metrics
  alias Ixway.Observe.Accretion
  alias Ixway.Observe.Blocks
  alias Ixway.Observe.Classify
  alias Ixway.Observe.{ContentBlock, Message, ToolCall}
  alias Ixway.Observe.Extract

  alias Ixway.Observe.Extract.{
    CallInsight,
    CallSelection,
    Detectors,
    Digest,
    Eligibility,
    LabeledCall,
    LabeledRequest,
    LabeledRequestCall,
    LabeledTurn,
    Labeler,
    TurnInsight,
    WorkContext
  }

  alias Ixway.Repo

  @tasks __MODULE__.Tasks

  @typedoc "One finished tool call, ready to label: its wire id and digest bytes."
  @type call :: %{
          tool_use_id: String.t(),
          use_signature: binary(),
          result_signature: binary(),
          digest: String.t()
        }

  @typedoc "One turn's digest bytes and the detector hits folded into them."
  @type digested :: %{digest: String.t(), candidates: [Detectors.candidate()]}

  @typedoc """
  What one request offers: the turn it closed, the turn its response finished
  (ADR-0282) or provisionally observed, and the finished calls of its open
  turn. Digest bytes and detector hits remain in memory only.
  """
  @type turn :: %{
          optional(:digest) => String.t(),
          optional(:candidates) => [Detectors.candidate()],
          optional(:auxiliary_class) => String.t(),
          optional(:finished) => digested(),
          optional(:observed) => digested(),
          optional(:calls) => [call()]
        }

  @typedoc "What `observe/2` decided, so a caller (and a test) can see which gate answered."
  @type outcome :: :off | :none | :stored | :dropped | {:ok, pid()}

  @doc false
  @spec start_link(opts :: keyword()) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl Supervisor
  def init(_opts) do
    # One in flight, and a refusal rather than a queue when it is taken.
    # `extract: 1` is the offered load the local engines this tier points at
    # want, and a bounded refusal is what makes ADR-0031's "missed labels are
    # accepted" a mechanism rather than a hope: a queue deep enough to hold
    # the backlog would be a queue holding prompt text.
    Supervisor.init([{Task.Supervisor, name: @tasks, max_children: 1}], strategy: :one_for_one)
  end

  @doc """
  The turn this settled request closed, if the tier wants it — built here and
  handed to `dispatch/2` once the ledger row it anchors to exists.

  Called from `Settlement.prepare/1`, which runs in a Broadway processor with
  the body already decoded and the class already resolved. The digest is built
  here, `N` wide, rather than in the chain-serialized writer; the writer only
  starts the task. Returns `nil` when there is nothing to do — the tier is
  off, no backend is configured, the class is one extraction must never label,
  or the request closed no turn.

  Never raises. A malformed body must cost its own label and never the ledger
  row this processor is preparing — the same boundary `Ixway.Observe.Writer`'s
  `isolate/2` draws one stage later, for the same reason.
  """
  @spec offer(body :: map() | nil, verdict :: Classify.verdict()) :: turn() | nil
  @spec offer(map() | nil, Classify.verdict(), keyword()) :: turn() | nil
  def offer(body, verdict, opts \\ [])

  def offer(body, %{class: class} = verdict, opts) when is_map(body) do
    if labelable?(verdict) and Extract.ephemeral_tier?() and Extract.configured_backend() != :off,
      do: build_offer(body, Atom.to_string(class), opts),
      else: nil
  end

  def offer(_undecodable, _verdict, _opts), do: nil

  # The loop rule, second layer. `in_thread?/1` already excludes every class
  # `Eligibility` does, so this is deliberately redundant with it — exactly as
  # `Eligibility`'s own class filter is redundant with accretion's `in_thread`
  # gate. The loop has to terminate even if one of the two ever changes.
  defp labelable?(%{class: class, in_thread?: in_thread?}),
    do:
      (in_thread? or Eligibility.auxiliary_enabled?(Atom.to_string(class))) and
        Atom.to_string(class) not in Eligibility.excluded_classes()

  defp build_offer(body, class, opts) when class in ["utility", "compaction"] do
    if opts[:completed?] == true and opts[:response_blocks] not in [nil, []] do
      {_provenance, messages} = Accretion.thread_messages(body)
      walked = Enum.map(messages, &walk/1)

      boundary =
        walked |> Enum.with_index() |> Enum.filter(fn {m, _} -> m.boundary? end) |> List.last()

      case boundary do
        nil ->
          nil

        {_message, index} ->
          auxiliary_offer(
            class,
            walked,
            index,
            Keyword.put(
              opts,
              :work_context,
              WorkContext.from_body(body, opts[:capture_provenance])
            )
          )
      end
    end
  rescue
    exception ->
      count(:failed)
      Logger.error("ephemeral auxiliary extraction failed: #{Exception.message(exception)}")
      nil
  end

  defp build_offer(body, _class, opts) do
    walked = walk_body(body)

    [
      build(walked, body, opts[:capture_provenance]),
      finished_offer(walked, body, opts),
      observed_offer(walked, body, opts),
      calls_offer(finished_calls(walked))
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      parts -> Enum.reduce(parts, %{}, &Map.merge(&2, &1))
    end
  end

  defp calls_offer([]), do: nil
  defp calls_offer(calls), do: %{calls: calls}

  defp finished_offer(walked, body, opts) do
    case finished_from(walked, body, opts) do
      {:ok, finished} -> %{finished: finished}
      :none -> nil
    end
  end

  defp observed_offer(walked, body, opts) do
    response = opts[:response_blocks] || []
    boundaries = for {%{boundary?: true}, index} <- Enum.with_index(walked), do: index

    if opts[:completed?] == true and boundaries != [] and
         Enum.any?(response, &(&1.block_type == "tool_use")) do
      open = walked |> Enum.drop(List.last(boundaries)) |> digest_messages()

      reply =
        for b <- response, b.block_type not in Digest.excluded_block_types(), do: b.canonical

      {:ok, observed} =
        digest_turn(
          open ++ [%{role: "assistant", blocks: reply}],
          body,
          opts[:capture_provenance],
          "ixway.observed-turn.v1\nPartial observation: this turn is still calling tools. " <>
            "Describe only work observed so far; do not infer completion.\n\n"
        )

      %{observed: observed}
    end
  end

  defp auxiliary_offer(class, walked, index, opts) do
    instructions = for b <- opts[:input_blocks] || [], b.section == :system, do: b.canonical

    output =
      for b <- opts[:response_blocks],
          b.block_type not in Digest.excluded_block_types(),
          do: b.canonical

    context = %{role: "system", auxiliary_class: class, blocks: instructions}
    selected = walked |> Enum.drop(index) |> digest_messages()
    response = if output == [], do: [], else: [%{role: "assistant", blocks: output}]

    messages =
      Enum.map(
        [context | selected] ++ response,
        &Map.put(&1, :work_context, opts[:work_context] || %{})
      )

    candidates = Detectors.detect(messages)

    %{
      digest: Digest.build(messages, candidates),
      candidates: candidates,
      auxiliary_class: class
    }
  end

  defp build(walked, body, provenance) do
    case closed_from(walked, body, provenance) do
      :none -> nil
      {:ok, turn} -> turn
    end
  rescue
    exception ->
      count(:failed)

      Logger.error(
        "ephemeral extraction failed: " <>
          Exception.format(:error, exception, __STACKTRACE__)
      )

      nil
  end

  @doc """
  Starts the labeling task for a turn `offer/2` built, anchored to the request
  that closed it.

  Called from the writer's batch side effects, because that is the first
  moment `gateway_requests.id` exists — the anchor is the whole reason this
  is not dispatched in the processor (ADR-0073). The call is a `start_child`
  and nothing more, so the single writer is never waiting on a backend.

  Returns `:none` when nothing was offered, `:stored` when the request's
  bodies are stored (`captured?: true`) and the stored tier labels it,
  `{:ok, pid}` when the task started, `:dropped` when the one labeling slot
  was busy.

  Never raises, and never exits, for the reason `offer/2` gives one stage
  earlier: a batch side effect must not cost the batch.
  """
  @spec dispatch(turn :: turn() | nil, request_id :: binary(), opts :: keyword()) :: outcome()
  def dispatch(turn, request_id, opts \\ [])

  def dispatch(nil, _request_id, _opts), do: :none

  # Stored bodies are the stored tier's to label, from the same digests.
  # Labeling here too would race it for one memo entry and spend the single
  # slot twice (ADR-0279).
  def dispatch(_turn, _request_id, captured?: true), do: :stored

  def dispatch(turn, request_id, _opts) do
    case Task.Supervisor.start_child(@tasks, fn -> run(turn, normalize(request_id)) end) do
      {:ok, pid} ->
        {:ok, pid}

      # The slot is taken. The next request in this turn re-offers it, and the
      # memo makes that free — so a drop costs a delay, not a label, unless
      # the session ends here.
      {:error, :max_children} ->
        count(:dropped)
        :dropped
    end
  catch
    # `Task.Supervisor.start_child/2` is a call, so a supervisor that is gone
    # exits the caller rather than raising. Shutdown orders this subtree below
    # the pipeline so it should not arise; costing a batch if it ever does is
    # not a trade worth leaving open.
    :exit, reason ->
      count(:failed)
      Logger.error("ephemeral extraction could not dispatch: #{inspect(reason)}")
      :none
  end

  # The writer holds raw 16-byte ids; the schema wants the string form.
  defp normalize(<<_::binary-16>> = raw), do: Ecto.UUID.load!(raw)
  defp normalize(id) when is_binary(id), do: id

  @doc """
  The turn this request's newest boundary just closed, digested and ready to
  label — or `:none` when the request has closed none.

  Pure, and deliberately so: it reads the body, never the database. For a
  turn one branch produced, the digest is byte-identical to the one
  `Digest.build/2` produces from that turn's accreted rows — see the
  moduledoc for why that matters and where it stops being true.
  """
  @spec closed_turn(body :: map()) :: {:ok, turn()} | :none
  @spec closed_turn(body :: map(), provenance :: map() | nil) :: {:ok, turn()} | :none
  def closed_turn(body, provenance \\ nil) when is_map(body),
    do: body |> walk_body() |> closed_from(body, provenance)

  defp walk_body(body) do
    {_provenance, messages} = Accretion.thread_messages(body)
    Enum.map(messages, &walk/1)
  end

  defp closed_from(walked, body, provenance),
    do: walked |> last_closed() |> digest_messages() |> digest_turn(body, provenance)

  defp digest_turn(messages, body, provenance, preamble \\ "")

  defp digest_turn([], _body, _provenance, _preamble), do: :none

  defp digest_turn(messages, body, provenance, preamble) do
    # Candidates are *not* resolved to `tool_calls` rows
    # (`Detectors.attach_tool_call_ids/2` is the stored path's step): there
    # are no rows, and the digest renders only a candidate's kind, title and
    # refs, so their absence cannot move the hash.
    context = WorkContext.from_body(body, provenance)
    messages = Enum.map(messages, &Map.put(&1, :work_context, context))
    candidates = Detectors.detect(messages)
    {:ok, %{digest: Digest.build(messages, candidates, preamble), candidates: candidates}}
  end

  @doc """
  The turn this request's response finished, digested and ready to label —
  or `:none` (ADR-0282).

  A response that asks for no tool call ends its turn: the agent stopped and
  the next thing in the thread, if anything, is a new boundary. That boundary
  is what `closed_turn/2` waits for, so the **last** turn of every thread —
  a conversation that ends, a subagent that answers once — was never labeled
  from memory. Here the whole turn is in hand: the request carries it up to
  the last tool result, and the response is its end.

  The digest is the one the next request's `closed_turn/2` would build, when
  the client replays the reply as sent: a response is canonicalized exactly
  as its replayed copy is (settlement hashes them to one row), so the two key
  one memo entry and the later offer is a memo hit.
  """
  @spec finished_turn(body :: map(), response_blocks :: [map()], provenance :: map() | nil) ::
          {:ok, digested()} | :none
  def finished_turn(body, response_blocks, provenance \\ nil) when is_map(body),
    do:
      finished_from(walk_body(body), body,
        completed?: true,
        response_blocks: response_blocks,
        capture_provenance: provenance
      )

  # A completed reply that asks for no tool call, in a request that opened a
  # turn. An interrupted response finished nothing, whatever it holds.
  defp finishes_turn?(true, [_ | _] = response, [_ | _]),
    do: not Enum.any?(response, &(&1.block_type == "tool_use"))

  defp finishes_turn?(_completed?, _response, _boundaries), do: false

  defp finished_from(walked, body, opts) do
    response = opts[:response_blocks] || []
    boundaries = for {%{boundary?: true}, index} <- Enum.with_index(walked), do: index

    if finishes_turn?(opts[:completed?], response, boundaries) do
      reply =
        for b <- response, b.block_type not in Digest.excluded_block_types(), do: b.canonical

      open = walked |> Enum.drop(List.last(boundaries)) |> digest_messages()
      reply_message = if reply == [], do: [], else: [%{role: "assistant", blocks: reply}]
      digest_turn(open ++ reply_message, body, opts[:capture_provenance])
    else
      :none
    end
  rescue
    exception ->
      count(:failed)
      Logger.error("ephemeral finished-turn extraction failed: #{Exception.message(exception)}")
      :none
  end

  @doc """
  The finished tool calls of the turn this request is still in, digested
  from the bytes in hand and filtered by `CallSelection.crosses_alone?/1`
  (ADR-0279).

  The open turn rather than only the newest results: every request of a
  turn re-offers its finished calls, so a call dropped while the labeling
  slot was busy is offered again by the next request. A call already paired
  is skipped before any backend call, so the repeat costs one query.
  Pure, like `closed_turn/2`; it never raises.
  """
  @spec offered_calls(body :: map()) :: [call()]
  def offered_calls(body) when is_map(body), do: body |> walk_body() |> finished_calls()

  defp finished_calls(walked) do
    open =
      case for({%{boundary?: true}, index} <- Enum.with_index(walked), do: index) do
        [] -> walked
        boundaries -> Enum.drop(walked, List.last(boundaries))
      end

    blocks = Enum.flat_map(open, & &1.blocks)
    results = for {"tool_result", %{"tool_use_id" => id} = r} <- blocks, into: %{}, do: {id, r}

    for {"tool_use", %{"id" => id} = use} <- blocks,
        result = Map.get(results, id),
        not is_nil(result),
        CallSelection.crosses_alone?(%{
          tool_name: use["name"],
          is_error: result["is_error"] == true,
          bytes: byte_len(use) + byte_len(result)
        }) do
      %{
        tool_use_id: id,
        use_signature: Blocks.call_signature("tool_use", use),
        result_signature: Blocks.call_signature("tool_result", result),
        digest: id |> Digest.call_from_blocks(use, result) |> Digest.build_call()
      }
    end
  rescue
    exception ->
      count_call(:failed)
      Logger.error("ephemeral call extraction failed: #{Exception.message(exception)}")
      []
  end

  defp byte_len(canonical), do: canonical |> Blocks.Encoder.encode() |> IO.iodata_length()

  @doc """
  Labels the offered calls not already paired, pairs each with the request
  that carried it, and pins the labels to any stored calls (ADR-0279).

  A memo hit costs no backend call, exactly as at turn grain. A refused
  label is lost rather than retried; the next request of the turn offers
  the call again.
  """
  @spec label_calls(backend :: module(), calls :: [call()], request_id :: Ecto.UUID.t() | nil) ::
          :ok
  def label_calls(backend, calls, request_id)

  def label_calls(_backend, [], _request_id), do: :ok

  def label_calls(backend, calls, request_id) do
    ids = Enum.map(calls, & &1.tool_use_id)

    paired =
      Repo.all(
        from p in LabeledRequestCall,
          where: p.tool_use_id in ^ids,
          select: {p.tool_use_id, p.use_signature, p.result_signature}
      )
      |> MapSet.new()

    fresh = Enum.reject(calls, &MapSet.member?(paired, call_identity(&1)))
    hashes = Enum.map(fresh, &Digest.hash(&1.digest))

    memo =
      Repo.all(from c in CallInsight, where: c.digest_hash in ^hashes)
      |> Map.new(&{&1.digest_hash, &1})

    for call <- fresh,
        %CallInsight{} = insight <- [call_insight(backend, call, memo)],
        not is_nil(request_id) do
      Repo.insert!(
        LabeledRequestCall.changeset(%LabeledRequestCall{}, %{
          gateway_request_id: request_id,
          tool_use_id: call.tool_use_id,
          use_signature: call.use_signature,
          result_signature: call.result_signature,
          call_insight_id: insight.id
        }),
        on_conflict: :nothing,
        conflict_target: [:tool_use_id, :use_signature, :result_signature]
      )
    end

    pin_calls(from(t in ToolCall, where: t.tool_use_id in ^Enum.map(fresh, & &1.tool_use_id)))
  end

  defp call_identity(call),
    do: {call.tool_use_id, call.use_signature, call.result_signature}

  defp call_insight(backend, call, memo) do
    case Map.get(memo, Digest.hash(call.digest)) do
      %CallInsight{} = insight ->
        count_call(:memo_hit)
        insight

      nil ->
        case Labeler.label_call(backend, %{digest: call.digest}) do
          {:ok, %CallInsight{} = insight} ->
            count_call(:labeled)
            insight

          {:error, _refused} ->
            count_call(:missed)
            nil
        end
    end
  end

  @doc """
  Pins paired call labels to the session's stored tool calls that have no
  label yet. Called when a request accretes, for a label that landed first.
  """
  @spec pin_request_calls(request_id :: Ecto.UUID.t()) :: :ok
  def pin_request_calls(request_id) do
    case Repo.one(
           from r in "gateway_requests",
             where: r.id == type(^request_id, :binary_id),
             select: type(r.derived_session_id, Ecto.UUID)
         ) do
      nil -> :ok
      session_id -> pin_calls(from(t in ToolCall, where: t.session_id == ^session_id))
    end
  end

  # Every stored call in scope whose wire id was paired and which carries no
  # label yet. An existing label is kept: a call labeled from stored content
  # stays as it is.
  defp pin_calls(scope) do
    paired =
      from t in scope,
        join: p in LabeledRequestCall,
        on: p.tool_use_id == t.tool_use_id

    # A wire pairing is necessary, never sufficient. Avoid evaluating the
    # historical turn set when no pairing can match; the full join still owns
    # signature, current consent/privacy and existing-label checks.
    if Repo.exists?(paired), do: pin_paired_calls(scope), else: :ok
  end

  defp pin_paired_calls(scope) do
    rows =
      Repo.all(
        from t in scope,
          join: m in Message,
          on: m.id == t.use_message_id,
          where: m.turn_id in subquery(Eligibility.eligible_turns_query()),
          join: ub in ContentBlock,
          on: ub.hash == t.use_block_hash,
          join: rb in ContentBlock,
          on: rb.hash == t.result_block_hash,
          join: p in LabeledRequestCall,
          on:
            p.tool_use_id == t.tool_use_id and p.use_signature == ub.call_sha256 and
              p.result_signature == rb.call_sha256,
          left_join: lc in LabeledCall,
          on: lc.tool_call_id == t.id,
          where: is_nil(lc.id),
          select: %{tool_call_id: t.id, call_insight_id: p.call_insight_id}
      )

    now = DateTime.utc_now()

    unless rows == [] do
      Repo.insert_all(
        LabeledCall,
        Enum.map(rows, &Map.merge(&1, %{id: Ecto.UUID.generate(), inserted_at: now})),
        on_conflict: :nothing,
        conflict_target: :tool_call_id
      )
    end

    :ok
  end

  # The turn between the last two boundaries. Fewer than two boundaries means
  # the conversation's first turn is still open and nothing has closed.
  defp last_closed(walked) do
    boundaries = for {%{boundary?: true}, index} <- Enum.with_index(walked), do: index

    case Enum.reverse(boundaries) do
      [open, closed | _earlier] -> Enum.slice(walked, closed, open - closed)
      _first_turn_or_none -> []
    end
  end

  # The wire message, reduced to what a boundary decision and a digest need.
  #
  # `Blocks.canonicalize/1` is what makes the parity claim true: it is the
  # same reduction settlement hashes and `Blocks.Store` writes into
  # `content_blocks.content`, so the map here is the map `Digest.load_turn/1`
  # decodes back out. The role defaults exactly as accretion's walk does —
  # byte-compatibility with rows already accreted forbids "cleaning that up".
  defp walk(message) do
    role = Map.get(message, "role") || "user"

    blocks =
      message
      |> Map.get("content")
      |> Blocks.lift_content()
      |> Enum.map(&Blocks.canonicalize/1)

    %{
      role: role,
      boundary?: Accretion.turn_boundary?(role, Enum.map(blocks, &elem(&1, 0))),
      blocks: blocks
    }
  end

  # Thinking is stripped here because `Digest.load_turn/1`'s query strips it
  # there. A message left with nothing also disappears there — it contributes
  # no rows to the join — so it disappears here too, or the two digests part
  # ways over a message neither of them renders.
  defp digest_messages(walked) do
    excluded = Digest.excluded_block_types()

    walked
    |> Enum.map(fn %{role: role, blocks: blocks} ->
      %{role: role, blocks: for({type, block} <- blocks, type not in excluded, do: block)}
    end)
    |> Enum.reject(&(&1.blocks == []))
  end

  @doc """
  Checks the memo, labels the turn, and anchors the label to the request that
  closed it.

  Returns what happened, which is also what is counted: `:memo_hit` when the
  digest already carries a label (zero backend calls — the same memo the Oban
  worker checks, keyed on the same hash), `:labeled` on a fresh label, and
  `:missed` when the backend refused.

  **Both outcomes anchor**, exactly as `Ixway.Observe.Extract.Worker` does at
  turn grain: a memo hit means this request's closed turn carries a label
  somebody else already bought, and the anchor is what lets a reader find it.
  Anchoring is additive and upserts on the request, so no other request's
  anchor moves (ADR-0033's rule, one grain over).

  `Labeler.label_turn/2` is still called with no `turn_id`, and the work
  products it writes carry `turn_id: nil`. The anchor is a pairing on the
  ledger row (ADR-0073); `anchor_turn/1` then pins the label to the stored
  turn when the request has accreted (ADR-0278).

  A miss is terminal on purpose. ADR-0031: the attempt rides the protocol's
  own redundancy, because the alternative — a retry queue — would have to
  hold the digest, and holding the digest is the retention decision this tier
  exists to avoid.
  """
  @spec label(
          backend :: module(),
          turn :: digested() | turn(),
          request_id :: Ecto.UUID.t() | nil,
          boundary :: String.t()
        ) :: :labeled | :memo_hit | :missed
  def label(backend, turn, request_id \\ nil, boundary \\ "closed")

  def label(backend, %{digest: digest, candidates: candidates}, request_id, boundary) do
    case Repo.get_by(TurnInsight, digest_hash: Digest.hash(digest)) do
      %TurnInsight{} = insight ->
        anchor(insight, request_id, boundary)
        count(:memo_hit)

      nil ->
        case Labeler.label_turn(backend, %{digest: digest, candidates: candidates}) do
          {:ok, %TurnInsight{} = insight} ->
            anchor(insight, request_id, boundary)
            count(:labeled)

          {:error, _refused} ->
            count(:missed)
        end
    end
  end

  # No request means no anchor, and that is a real state rather than an
  # omission: `label/2` is also the seam a test drives directly, and a turn
  # labeled outside a settlement has no ledger row to point at.
  defp anchor(_insight, nil, _boundary), do: :ok

  defp anchor(%TurnInsight{} = insight, request_id, boundary) do
    Repo.insert!(
      LabeledRequest.changeset(%LabeledRequest{}, %{
        gateway_request_id: request_id,
        turn_insight_id: insight.id,
        boundary: boundary
      }),
      on_conflict: [set: [turn_insight_id: insight.id]],
      conflict_target: [:gateway_request_id, :boundary]
    )

    anchor_turn(request_id)
    schedule_session(request_id)
  end

  @doc """
  Pins the label a request's closed turn carries to that turn's stored row,
  once both exist (ADR-0278).

  Without capture, accretion still mints the thread from block identities,
  so the turn this request closed has a `messages` row. Every reader prefers
  stored turns over ledger anchors, so a label left only on the request would
  hide behind a stored turn that reads as unlabeled.

  The label and the thread finish in either order. This runs when the label
  lands and again when the request accretes; whichever is second writes the
  row. The closed turn is the one between the thread's last two boundaries,
  the same rule `closed_turn/2` applies to the bytes. An existing anchor is
  kept: a turn the stored tier labeled from its full content stays as it is.
  """
  @spec anchor_turn(request_id :: Ecto.UUID.t()) :: :ok
  def anchor_turn(request_id) do
    anchors = Repo.all(from l in LabeledRequest, where: l.gateway_request_id == ^request_id)

    if anchors != [] and not Eligibility.private_request?(request_id) and
         accreted_in_thread?(request_id) do
      boundaries = thread_boundary_ids(request_id)
      Enum.each(anchors, &pin_turn(&1, boundaries))
    end

    :ok
  end

  defp pin_turn(%LabeledRequest{boundary: boundary, turn_insight_id: insight_id}, boundaries) do
    with turn_id when is_binary(turn_id) <- anchored_turn_id(boundary, boundaries),
         false <- Eligibility.private_turn?(turn_id) do
      Repo.insert!(
        LabeledTurn.changeset(%LabeledTurn{}, %{
          turn_id: turn_id,
          turn_insight_id: insight_id,
          provisional: boundary == "observed"
        }),
        on_conflict:
          from(l in LabeledTurn,
            where: l.provisional,
            update: [set: [turn_insight_id: ^insight_id, provisional: ^(boundary == "observed")]]
          ),
        conflict_target: :turn_id,
        # The conditional upsert deliberately keeps a complete label. Ecto
        # otherwise treats that successful no-op as a stale insert.
        allow_stale: true
      )
    end
  end

  defp accreted_in_thread?(request_id) do
    Repo.exists?(
      from r in "gateway_requests",
        where: r.id == type(^request_id, :binary_id) and r.in_thread and not is_nil(r.accreted_at)
    )
  end

  defp thread_boundary_ids(request_id) do
    for %{turn_boundary: true, id: id} <- Accretion.thread_rows(request_id), do: id
  end

  # A closed turn is the one between the thread's last two boundaries, the
  # rule `closed_turn/2` applies to the bytes; a finished turn is the one the
  # last boundary opened (ADR-0282), the rule `finished_turn/3` applies.
  defp anchored_turn_id("finished", boundaries), do: List.last(boundaries)
  defp anchored_turn_id("observed", boundaries), do: List.last(boundaries)

  defp anchored_turn_id(_closed, boundaries) do
    case Enum.take(boundaries, -2) do
      [closed, _open] -> closed
      _first_turn_or_none -> nil
    end
  end

  # The session tier's live trigger (ADR-0041) fires from accretion, which
  # never runs here — so without this a no-capture session is labelable and
  # nothing ever asks. Gated inside `Extract.schedule_session/1` on the session
  # tier's own switch, as everywhere.
  #
  # The deriver may not have resolved the session yet. It checks the anchor
  # after committing identity as well, so either completion order schedules
  # the session without depending on a later request (ADR-0189).
  defp schedule_session(request_id) do
    Repo.one(
      from r in "gateway_requests",
        where: r.id == ^Ecto.UUID.dump!(request_id),
        select: type(r.derived_session_id, Ecto.UUID)
    )
    |> Extract.schedule_session()

    :ok
  end

  @doc false
  def schedule_derived_session(request_id, session_id) do
    if Extract.session_tier?() and
         Repo.exists?(from l in LabeledRequest, where: l.gateway_request_id == ^request_id) do
      Extract.schedule_session(session_id)
    end

    :ok
  end

  # Resolved in the task rather than carried from the offer: the operator may
  # have turned the tier off while this turn waited for the slot.
  defp run(turn, request_id) do
    if Extract.ephemeral_tier?() and auxiliary_allowed?(turn) and
         not Eligibility.private_request?(request_id) do
      case Extract.configured_backend() do
        {:ok, backend} ->
          outcome = label_offered_turn(backend, turn, request_id)
          label_finished_turn(backend, turn, request_id)
          label_observed_turn(backend, turn, request_id)
          label_calls(backend, Map.get(turn, :calls, []), request_id)
          outcome

        :off ->
          :missed
      end
    else
      :missed
    end
  end

  # A request inside a tool loop closes no turn and offers only its calls.
  defp label_offered_turn(backend, %{digest: _} = turn, request_id),
    do: label(backend, turn, request_id)

  defp label_offered_turn(_backend, _calls_only, _request_id), do: :none

  defp label_finished_turn(backend, %{finished: finished}, request_id),
    do: label(backend, finished, request_id, "finished")

  defp label_finished_turn(_backend, _turn, _request_id), do: :none

  defp label_observed_turn(backend, %{observed: observed}, request_id) do
    # Derivation and extraction can finish in either order. When the thread
    # exists, its serving turn is the exact target; otherwise the request
    # anchor is pinned by Derive after the thread is written.
    labeled? =
      Repo.exists?(
        from r in "gateway_requests",
          join: l in LabeledTurn,
          on: l.turn_id == r.serving_turn_id,
          where: r.id == type(^request_id, :binary_id)
      )

    if labeled?, do: :none, else: label(backend, observed, request_id, "observed")
  end

  defp label_observed_turn(_backend, _turn, _request_id), do: :none

  defp auxiliary_allowed?(%{auxiliary_class: class}), do: Eligibility.auxiliary_enabled?(class)
  defp auxiliary_allowed?(_turn), do: true

  # Coverage, as a live counter rather than a Postgres fact: this tier stores
  # no turns, so "turns seen versus turns labeled" is not a question the
  # database can answer (ADR-0031's audit consequence, ADR-0072).
  defp count(outcome) do
    Metrics.inc("ixway_extract_ephemeral_turns_total", outcome: Atom.to_string(outcome))
    outcome
  end

  defp count_call(outcome) do
    Metrics.inc("ixway_extract_ephemeral_calls_total", outcome: Atom.to_string(outcome))
    outcome
  end
end
