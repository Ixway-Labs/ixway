defmodule Ixway.Shape do
  @moduledoc """
  Request shaping — the pipeline stage that may rewrite `tool_result` content
  on its way upstream, and the rules that keep it from ever being the cause
  of a prompt-cache miss.

  `apply/4` sits in the gateway plug between the routing decision and the
  upstream call. It is a no-op that returns the client's bytes unless the
  session's **arm** is `:shape`, and the passthrough path is literally
  untouched code: the arm is decided first, and `:passthrough` returns
  before anything reads the body.

  ## The arm

  The operator's switch (`shaping.enabled`, an `Ixway.Settings` key with
  `IXWAY_SHAPING` above it) turns shaping on for the deployment. When it is
  on, every session the client names is on the `:shape` arm unless its
  policy says `shape: false` — the holdout seam `Ixway.Gateway.Policy`
  already hashes on the hot-path session id. Two rules make stickiness real
  rather than aspirational. A session whose `source` is `"generated"` — the
  gateway minted the id because the client asserted nothing — is **always
  passthrough**, since hashing a per-request id would flip the arm per
  request. And `count_tokens` is never shaped, or the client's estimate
  diverges from the real call. `Ixway.Shape.Sessions` records each
  session's decision at its first request and keeps it: turning the switch
  **on**, or changing the allowlist, reaches sessions that start afterwards;
  turning it **off** is the kill switch and applies at once. The arm is
  recorded on the envelope so `mix ixway.audit` can check that every request
  in one derived session carries the same one.

  ## Deterministic re-shape on every turn

  The client resends the whole conversation each turn with its *original*
  tool results; the provider cached the *shaped* form. So every shapeable
  block is re-shaped on every turn, and the verdict for a block is a **pure
  function of the block's bytes plus the static family list** — never
  session history, never context pressure. Same bytes in, same bytes out,
  by construction. `Ixway.Shape.Cache` memoizes verdicts by content hash as
  an accelerator only; a cold or wrong node reproduces identical bytes.

  ## Fail-open

  The work runs in a task under a hard deadline (`shaping.deadline_ms`, default
  #{20}ms). A task that misses it is killed, the original bytes go up, and
  `[:ixway, :shape, :timeout]` is emitted. `Ixway.Shape.Breaker` latches
  the node to passthrough after consecutive failures, so a broken family
  costs one deadline per request for a handful of requests and then nothing.
  Nothing here can fail a request.

  ## Configuration

  Every knob is an operator setting (ADR-0032; `Ixway.Operator.Settings`),
  resolved environment > store > default: the switch `shaping.enabled`, the
  allowlist `shaping.families`, `shaping.retrieval`, the deadline
  (`shaping.deadline_ms`), the absolute byte cap
  (`shaping.max_block_bytes`), the breaker (`shaping.breaker_threshold`,
  `shaping.breaker_cooldown_ms`) and `shaping.measure_savings` — the opt-in
  for `Ixway.Observe.ShapeSavings`'s `count_tokens` call, off by default
  because it is an upstream call the client never made. Several fall back to
  `config :ixway, Ixway.Shape` while nothing is set above them; the shipped
  config (`config/defaults.exs`) is

      config :ixway, Ixway.Shape,
        families: [],
        measure_savings: false

  so a deployment that sets nothing shapes nothing. `families` is the bottom
  layer of the allowlist, in order of preference; each is an
  `Ixway.Shape.Family`, and `available_families/0` lists every one this
  build ships. With no families allowed the `:shape` arm scans and forwards
  the original bytes.

  ## What bounds the work, and why it is a ceiling rather than a deadline

  Two ceilings decide whether a block is offered at all, and both are pure
  functions of the block's bytes and the session's family list, so a
  declined block is declined identically on every turn and every node and
  the decline memoizes like any other verdict.

  `max_block_bytes` (default 128KB) is the absolute cap. Beneath it each
  family gets its own, derived from what a byte costs it
  (`Family.cost_per_byte_ns/0`) and the deadline — see `block_ceiling/1`.
  That second ceiling exists because the first was calibrated against one
  family's fold and is far too generous for the most expensive:
  `json_array` proves its own losslessness by re-encoding and re-decoding
  every cell, and a 60KB block of uniform rows measured 22ms against the
  20ms deadline, which is a timeout on **every** turn.

  The distinction between a decline and a deadline kill is the whole point.
  A kill depends on how loaded the box was that second, and forwarding the
  client's bytes on one turn of a session whose earlier turns went upstream
  shaped is a prompt-cache miss — the exact cost shaping exists to avoid,
  paid twice, because the turn after it shapes again. Predicting the cost
  and declining is the same answer every time.

  Dispatch classifies a block once rather than once per family
  (`detection/1`, `Family.detects/0`): the classifier returns a single
  verdict, so only families claiming that verdict are offered (more than one
  may share it, in allowlist order). Asking families with other claims was
  three whole-text scans that could only answer "no". The ceilings are applied
  *before* that classification, so a block no family can afford costs the scan
  that found it and nothing more.

  `apply/5` also skips the body entirely for an ingress dialect whose
  requests carry no top-level `messages` array; `apply/4` is that with the
  Anthropic dialect assumed.
  """

  alias Ixway.Operator.Settings
  alias Ixway.Shape.{Breaker, Cache, Classify, Marker, Originals, Retrieval, Sessions, Splicer}

  # The absolute cap: a block larger than this is never offered to any
  # family. The folds are linear but a 365KB log block measured 37ms against
  # a 20ms deadline, and a timeout is not memoized — the task is killed
  # before it can answer — so one oversized block re-sent every turn would
  # time out every turn and latch the breaker. Declining it is a memoized
  # verdict; the block goes up as the client sent it.
  #
  # It is not sufficient on its own: it was calibrated against one family's
  # fold, and `block_ceiling/1` derives a tighter, per-family one from what a
  # byte actually costs that family.

  # Ingress dialects whose request body carries no top-level `messages` array
  # at all, so the scan is guaranteed to find nothing. See `apply/5`.
  # A Gemini body states its turns under `contents` with `functionResponse`
  # parts, which no family's span reader knows (ADR-0294).
  @unscanned_dialects [:responses, :openai_completions, :gemini]

  # How much of the deadline a single block's *predicted* cost may claim. The
  # rest is margin: for a box slower than the one the families' coefficients
  # were measured on, and for the other blocks in the same request. See
  # `block_ceiling/1`.
  @block_safety 3

  defmodule Result do
    @moduledoc """
    What shaping did to one request.

    `body` is what goes upstream — the client's own binary whenever nothing
    changed, so the passthrough egress relays the same reference it always
    did. `blocks` lists the blocks that changed, for the envelope.
    """

    @type outcome ::
            :passthrough
            | :no_spans
            | :unchanged
            | :shaped
            | :scan_error
            | :timeout
            | :failed
            | :breaker_open

    @type block :: %{
            message_index: non_neg_integer(),
            block_index: non_neg_integer(),
            kind: :string | :array,
            family: atom(),
            bytes_before: non_neg_integer(),
            bytes_after: non_neg_integer(),
            markers: [Marker.id()]
          }

    @type t :: %__MODULE__{
            arm: :shape | :passthrough,
            outcome: outcome(),
            body: binary(),
            blocks: [block()],
            candidates: non_neg_integer(),
            elapsed_us: non_neg_integer()
          }

    @enforce_keys [:arm, :outcome, :body]
    defstruct [:arm, :outcome, :body, blocks: [], candidates: 0, elapsed_us: 0]

    @doc "Whether the forwarded bytes differ from the client's."
    @spec changed?(t()) :: boolean()
    def changed?(%__MODULE__{outcome: :shaped}), do: true
    def changed?(%__MODULE__{}), do: false

    @doc """
    The plain map the envelope carries: arm, outcome, the changed blocks,
    and `forwarded_body` only when the bytes differ — a request whose wire
    body was the client's own has nothing to store twice.
    """
    @spec to_envelope(t()) :: map()
    def to_envelope(%__MODULE__{} = result) do
      %{
        arm: result.arm,
        outcome: result.outcome,
        blocks: result.blocks,
        candidates: result.candidates,
        elapsed_us: result.elapsed_us,
        forwarded_body: if(changed?(result), do: result.body)
      }
    end
  end

  @doc """
  Which arm this request is on, and with which families.

  `count_tokens` and generated-id sessions are passthrough regardless of
  anything. Otherwise the answer is the session's — decided at its first
  request from the operator's switch (`shaping.enabled`), the policy (a
  `shape: false` policy opts its sessions out; a holdout), and the family
  allowlist (`shaping.families`), then kept for the session's life by
  `Ixway.Shape.Sessions`. The switch being **off** overrides a recorded
  `:shape` arm immediately — the kill switch — without erasing the record,
  so a session that was shaping resumes when the switch comes back on. A
  session whose first request came while the switch was off stays
  passthrough.
  """
  @spec decision(kind :: atom(), session :: map(), policy :: map() | nil) ::
          {:shape, [module()]} | {:passthrough, []}
  def decision(:count_tokens, _session, _policy), do: {:passthrough, []}
  # Embeddings bytes are text to embed, not a transcript to compress, and a
  # session must not have its arm frozen by one (ADR-0293).
  def decision(:embeddings, _session, _policy), do: {:passthrough, []}
  def decision(_kind, %{source: "generated"}, _policy), do: {:passthrough, []}

  def decision(_kind, %{id: session_id}, policy) when is_binary(session_id) do
    enabled? = enabled?()
    recorded = Sessions.resolve(session_id, fn -> first_decision(enabled?, policy) end)

    if enabled?, do: recorded, else: {:passthrough, []}
  end

  def decision(_kind, _session, _policy), do: {:passthrough, []}

  defp first_decision(false, _policy), do: {:passthrough, []}
  defp first_decision(true, %{shape: false}), do: {:passthrough, []}

  # A lossy family is offered only while the retrieval channel is on — the
  # settings layer already refuses to *enable* one without it, and this is
  # the same rule at the point of use, so a switch flipped between the two
  # writes cannot shape a session whose markers nothing could redeem.
  defp first_decision(true, _policy) do
    families = allowed_families()
    {:shape, if(Retrieval.enabled?(), do: families, else: Enum.reject(families, &lossy?/1))}
  end

  @doc "Whether the operator's switch (`shaping.enabled`) is on."
  @spec enabled?() :: boolean()
  def enabled? do
    case Settings.resolve("shaping.enabled") do
      {:ok, %{value: true}} -> true
      _off_or_unknown -> false
    end
  end

  @doc """
  The families a session starting now would be offered: the
  `shaping.families` allowlist resolved to modules, or the compiled-default
  list (`families/0`) while nothing has been set above it.
  """
  @spec allowed_families() :: [module()]
  def allowed_families do
    case Settings.resolve("shaping.families") do
      {:ok, %{source: :default}} -> families()
      {:ok, %{value: names}} -> family_modules(names)
      {:error, _unknown} -> families()
    end
  end

  @doc "The names (`family/0`) a `shaping.families` entry may carry: every family this build ships plus any the compiled default names."
  @spec family_names() :: [String.t()]
  def family_names, do: known_families() |> Map.keys() |> Enum.sort()

  @doc "Resolves family names to modules, dropping names no longer shipped."
  @spec family_modules([String.t()]) :: [module()]
  def family_modules(names) when is_list(names) do
    known = known_families()
    names |> Enum.map(&Map.get(known, to_string(&1))) |> Enum.reject(&is_nil/1)
  end

  # How a harness or a test family that is not shipped (`Ixway.ShapeTestFamily`)
  # reaches the allowlist without being declared available to operators.
  defp known_families do
    (available_families() ++ families())
    |> Enum.uniq()
    |> Map.new(&{to_string(&1.family()), &1})
  end

  @doc """
  Whether a family drops bytes — by module, or by the name the allowlist
  carries. A name this build does not know is not lossy; it is refused
  elsewhere as unknown.
  """
  @spec lossy?(family :: module() | String.t() | atom()) :: boolean()
  def lossy?(family) when is_atom(family) and not is_nil(family) do
    if Code.ensure_loaded?(family) and function_exported?(family, :lossy?, 0),
      do: family.lossy?() == true,
      else: lossy_by_name?(to_string(family))
  end

  def lossy?(name) when is_binary(name), do: lossy_by_name?(name)
  def lossy?(_other), do: false

  defp lossy_by_name?(name) do
    case Map.get(known_families(), name) do
      nil -> false
      module -> lossy?(module)
    end
  end

  @doc "The arm alone — `decision/3` without the families."
  @spec arm(kind :: atom(), session :: map(), policy :: map() | nil) :: :shape | :passthrough
  def arm(kind, session, policy), do: kind |> decision(session, policy) |> elem(0)

  @doc """
  Shapes a request body, or returns it untouched.

  Never raises and never blocks past the deadline.
  """
  @spec apply(raw_body :: binary(), kind :: atom(), session :: map(), policy :: map() | nil) ::
          Result.t()
  def apply(raw_body, kind, session, policy),
    do: apply(raw_body, kind, :anthropic, session, policy, [])

  @doc """
  `apply/4` with the ingress dialect, which decides whether the body is worth
  scanning at all.

  Two dialects provably carry no top-level `messages` array — the Responses
  body states its turns under `input` (ADR-0025) and `/v1/completions` sends
  a `prompt` — so the scanner would walk a whole body, find nothing, and
  charge the request for it. Codex's bodies are the large ones, so this is
  the case worth skipping. `:openai_chat` is *not* skipped: it is an open
  ingress for any OpenAI-compatible client and nothing validates its block
  types, so declining to scan it would be a bet on a schema we do not
  control. The gate only ever means "we shaped less", never "we sent
  different bytes".

  It sits here rather than in `decision/3` on purpose. `decision/3` feeds
  `Ixway.Shape.Sessions`, which freezes a session's arm for its life; making
  the arm depend on the dialect would let one `/v1/responses` request pin a
  mixed-dialect session to passthrough forever and would show up as a false
  `mix ixway.audit` arm-stickiness finding. The arm stays what the operator's
  switch says; only the scan is skipped.
  """
  @spec apply(
          raw_body :: binary(),
          kind :: atom(),
          dialect_id :: atom(),
          session :: map(),
          policy :: map() | nil
        ) :: Result.t()
  def apply(raw_body, kind, dialect_id, session, policy) when is_binary(raw_body),
    do: apply(raw_body, kind, dialect_id, session, policy, [])

  @doc """
  `apply/5` with options. `owner:` is the id of the virtual key the request
  authenticated as — who may redeem a lossy marker minted here. Without it
  no lossy fold is applied: an original nobody could retrieve is not stored,
  and a fold whose original is not stored is rejected.
  """
  @spec apply(
          raw_body :: binary(),
          kind :: atom(),
          dialect_id :: atom(),
          session :: map(),
          policy :: map() | nil,
          opts :: [owner: String.t()]
        ) :: Result.t()
  def apply(raw_body, kind, dialect_id, session, policy, opts) when is_binary(raw_body) do
    case decision(kind, session, policy) do
      {:passthrough, _none} ->
        %Result{arm: :passthrough, outcome: :passthrough, body: raw_body}

      {:shape, _families} when dialect_id in @unscanned_dialects ->
        %Result{arm: :shape, outcome: :no_spans, body: raw_body}

      {:shape, families} ->
        shape(raw_body, families, Keyword.get(opts, :owner))
    end
  end

  @doc """
  The compiled-default family allowlist (`config :ixway, Ixway.Shape,
  families:`), in order of preference — the bottom layer under the
  `shaping.families` setting.
  """
  @spec families() :: [module()]
  def families, do: Keyword.get(config(), :families, [])

  # Every family this build ships. The allowlist is a subset of these by
  # name; a name that is not here is refused at the point of change.
  @available_families [
    Ixway.Shape.Families.Compaction,
    Ixway.Shape.Families.Search,
    Ixway.Shape.Families.Diff,
    Ixway.Shape.Families.Log,
    # Lossy: enableable only with the retrieval channel on,
    # and on the store layer only once the benchmark harness has cleared it.
    Ixway.Shape.Families.Extractive,
    Ixway.Shape.Families.Sampling
  ]

  @doc "Every family module this build ships, allowlisted or not."
  @spec available_families() :: [module()]
  def available_families, do: @available_families

  @doc "The hard deadline for one request's shaping work."
  @spec deadline_ms() :: pos_integer()
  def deadline_ms, do: Settings.value!("shaping.deadline_ms")

  @doc "The largest block any family is offered; larger ones are left as the client sent them."
  @spec max_block_bytes() :: pos_integer()
  def max_block_bytes, do: Settings.value!("shaping.max_block_bytes")

  @doc """
  The largest block *this* family is offered.

  `max_block_bytes` alone was calibrated against one family's fold on a
  365KB block and is far too generous for the most expensive one:
  `json_array` re-encodes and re-decodes every cell to prove its own
  losslessness, and a 60KB block of uniform rows measured 22ms against the
  20ms deadline — a timeout on **every turn**, since a timeout is never
  memoized, and five in a row latch the breaker for the whole node. Whether
  a block is folded then depends on how loaded the box was, and a session
  whose earlier turns went upstream shaped forwards different bytes for one
  turn, which is a prompt-cache miss caused by ixway.

  So each family declares what a byte costs it (`Family.cost_per_byte_ns/0`)
  and gets the largest block that prediction keeps inside the deadline,
  divided by #{@block_safety} — the margin for a box slower than the one the
  numbers were taken on, and for the other blocks in the same request. A
  block over that ceiling is **declined**: a pure function of its bytes and
  the family list, so it memoizes and reads the same on every turn and every
  node. A family that declares no cost is bounded only by `max_block_bytes`.

  Raising `deadline_ms` raises every ceiling with it — up to
  `max_block_bytes`, where each in turn saturates (on the shipped
  coefficients and the 128KB cap: `diff` at about 31ms, `search` at 39ms,
  `log` at 47ms, `json_array` at 142ms). Past a family's saturation point
  the cap is the binding constraint and the deadline does nothing for it.

  Residual, and deliberately not fixed here: the ceiling bounds one block,
  not a request carrying several large *cold* blocks at once. The deadline
  and the breaker remain the backstop for that, as they were.
  """
  @spec block_ceiling(family :: module()) :: pos_integer()
  def block_ceiling(family) do
    case cost_per_byte_ns(family) do
      nil -> max_block_bytes()
      ns -> min(max_block_bytes(), div(deadline_ms() * 1_000_000, @block_safety * ns))
    end
  end

  defp cost_per_byte_ns(family) do
    if Code.ensure_loaded?(family) and function_exported?(family, :cost_per_byte_ns, 0),
      do: family.cost_per_byte_ns()
  end

  defp shape(raw_body, families, owner) do
    case Breaker.checkout() do
      :open ->
        :telemetry.execute([:ixway, :shape, :breaker_open], %{count: 1}, %{})
        %Result{arm: :shape, outcome: :breaker_open, body: raw_body}

      {:ok, generation} ->
        run(raw_body, families, owner, deadline_ms(), generation)
    end
  end

  # The task is the fail-open boundary: whatever a family does — raise, loop,
  # allocate — happens in a process that can be killed without touching the
  # request's own. Binaries over 64 bytes are shared, not copied, so handing
  # the body to the task costs nothing proportional to its size.
  defp run(raw_body, families, owner, deadline_ms, generation) do
    started = System.monotonic_time(:microsecond)
    task = Task.async(fn -> guarded(raw_body, families, owner) end)

    case Task.yield(task, deadline_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, %Result{} = result} ->
        Breaker.record_success(generation)
        result = %{result | elapsed_us: System.monotonic_time(:microsecond) - started}
        emit(result)
        result

      {:ok, {:failed, reason}} ->
        failed(raw_body, reason, started, generation)

      {:exit, reason} ->
        failed(raw_body, reason, started, generation)

      nil ->
        Breaker.record_failure(generation)
        :telemetry.execute([:ixway, :shape, :timeout], %{count: 1}, %{deadline_ms: deadline_ms})
        %Result{arm: :shape, outcome: :timeout, body: raw_body, elapsed_us: elapsed(started)}
    end
  end

  # The fail-open boundary proper. `Task.async/1` links the worker to the
  # request process, so a family that raised would take the request down
  # with it before `Task.yield/2` ever saw an exit — the unit suite watched
  # exactly that happen. The exception is caught here, inside the task, and
  # handed back as a value; the request forwards the client's bytes and the
  # breaker counts the failure. This is a boundary rescue in the AGENTS.md
  # sense: the alternative is a 500 for a request shaping was never allowed
  # to fail.
  defp guarded(raw_body, families, owner) do
    do_shape(raw_body, families, owner)
  rescue
    exception -> {:failed, {:exception, Exception.message(exception)}}
  catch
    kind, reason -> {:failed, {kind, reason}}
  end

  defp failed(raw_body, reason, started, generation) do
    Breaker.record_failure(generation)
    :telemetry.execute([:ixway, :shape, :failed], %{count: 1}, %{reason: reason})
    %Result{arm: :shape, outcome: :failed, body: raw_body, elapsed_us: elapsed(started)}
  end

  defp elapsed(started), do: System.monotonic_time(:microsecond) - started

  defp emit(%Result{} = result) do
    {bytes_before, bytes_after} =
      Enum.reduce(result.blocks, {0, 0}, fn block, {before, after_} ->
        {before + block.bytes_before, after_ + block.bytes_after}
      end)

    :telemetry.execute(
      [:ixway, :shape, :applied],
      %{
        blocks: length(result.blocks),
        candidates: result.candidates,
        bytes_before: bytes_before,
        bytes_after: bytes_after,
        elapsed_us: result.elapsed_us
      },
      %{outcome: result.outcome}
    )
  end

  defp do_shape(raw_body, families, owner) do
    case Splicer.scan(raw_body) do
      :error ->
        %Result{arm: :shape, outcome: :scan_error, body: raw_body}

      {:ok, []} ->
        %Result{arm: :shape, outcome: :no_spans, body: raw_body}

      {:ok, spans} ->
        {replacements, blocks} =
          Enum.reduce(spans, {[], []}, fn span, acc ->
            bytes = Splicer.slice(raw_body, span)
            collect(verdict(bytes, span.kind, families), span, bytes, owner, acc)
          end)

        case replacements do
          [] ->
            %Result{arm: :shape, outcome: :unchanged, body: raw_body, candidates: length(spans)}

          _changed ->
            %Result{
              arm: :shape,
              outcome: :shaped,
              body: Splicer.splice(raw_body, replacements),
              blocks: Enum.reverse(blocks),
              candidates: length(spans)
            }
        end
    end
  end

  defp collect(:unchanged, _span, _bytes, _owner, acc), do: acc

  defp collect({:shaped, family, replacement}, span, bytes, _owner, acc),
    do: collected(family, replacement, [], span, bytes, acc)

  # A lossy verdict is applied only once every original it names is stored
  # for this request's key — on *this* turn, memo hit or not. The memo holds
  # the verdict because it is pure; whether a marker is redeemable right now
  # is not, so it is re-established per turn and a failure forwards the
  # client's bytes for the block rather than a marker nothing could redeem.
  defp collect({:shaped, family, replacement, originals}, span, bytes, owner, acc) do
    case store_originals(originals, owner) do
      :ok ->
        collected(family, replacement, Enum.map(originals, &elem(&1, 0)), span, bytes, acc)

      {:error, reason} ->
        rejected(family, reason)
        acc
    end
  end

  defp collected(family, replacement, markers, span, bytes, {replacements, blocks}) do
    block = %{
      message_index: span.message_index,
      block_index: span.block_index,
      kind: span.kind,
      family: family,
      bytes_before: byte_size(bytes),
      bytes_after: byte_size(replacement),
      markers: markers
    }

    {[{span, replacement} | replacements], [block | blocks]}
  end

  defp store_originals(_originals, nil), do: {:error, :no_owner}

  defp store_originals(originals, owner) do
    Enum.reduce_while(originals, :ok, fn {marker, original}, :ok ->
      case Originals.put(marker, original, owner) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp rejected(family, reason) do
    :telemetry.execute([:ixway, :shape, :lossy_rejected], %{count: 1}, %{
      family: family,
      reason: reason
    })
  end

  @doc """
  The `Ixway.Shape.Classify` verdict for a block's text, memoized.

  The three text families gate `applicable?/2` on this, and each of them
  asks again inside `shape/2`, so the same text was classified up to four
  times per block before this existed — a full line scan each time, which on
  a 72KB block is milliseconds apiece against a 20ms deadline. The
  classification is a pure function of the text, so the memo cannot change
  an answer; it only stops the repeat. A cold table computes the same
  verdict, which is what makes the memo safe to clear at any moment.
  """
  @spec detection(text :: binary()) :: Classify.family()
  def detection(text) when is_binary(text) do
    key = {:detect, :crypto.hash(:sha256, text)}

    case Cache.get(key) do
      # The guard is the type narrowing and the collision guard both: the memo
      # holds verdicts under a different key namespace, and a classification
      # is always an atom.
      {:ok, family} when is_atom(family) ->
        family

      _miss ->
        family = Classify.family(text)
        Cache.put(key, family)
        family
    end
  end

  # The verdict for one block: memoized under the content hash and the
  # family list, computed from nothing else.
  defp verdict(_bytes, _kind, []), do: :unchanged

  defp verdict(bytes, kind, families) do
    # The key carries everything the verdict depends on. That is the family
    # list *and* the two config values the ceilings derive from: raising
    # `deadline_ms` raises every ceiling, and a memo keyed only by the family
    # list would keep answering with the old ceiling's decline until the TTL
    # swept it.
    key =
      {:verdict, :crypto.hash(:sha256, bytes),
       :erlang.phash2({families, deadline_ms(), max_block_bytes()})}

    case Cache.get(key) do
      {:ok, verdict} ->
        verdict

      :miss ->
        verdict = compute(bytes, kind, families)
        Cache.put(key, verdict)
        verdict
    end
  end

  # First applicable family whose output is strictly smaller wins. The
  # inflation guard is what makes a lossless fold safe to apply blindly: a
  # fold that does not shrink the block is not applied, so the worst case
  # is the client's own bytes.
  defp compute(bytes, kind, families) do
    if byte_size(bytes) > max_block_bytes() do
      :unchanged
    else
      value = Jason.decode!(bytes)
      pick(value, bytes, kind, families)
    end
  end

  defp pick(value, bytes, kind, families) do
    # The ceiling is applied FIRST, before the classification: it exists to
    # stop the request paying for a block it will not fold, and classifying
    # a 100KB block and *then* declining it pays most of the cost anyway.
    # With every family over its ceiling there is nothing left to ask, so the
    # block is declined without being read at all.
    case Enum.reject(families, &(byte_size(bytes) > block_ceiling(&1))) do
      [] -> :unchanged
      affordable -> ask(affordable, value, bytes, kind)
    end
  end

  defp ask(families, value, bytes, kind) do
    families
    |> offer_to(value, kind)
    |> Enum.find_value(:unchanged, fn family ->
      with true <- family.applicable?(value, kind),
           {:ok, shaped, originals} <- normalize(family.shape(value, kind), family),
           replacement = Jason.encode!(shaped),
           true <- byte_size(replacement) < byte_size(bytes),
           :ok <- redeemable(replacement, originals, family) do
        shaped(family.family(), replacement, originals)
      else
        _skip -> nil
      end
    end)
  end

  defp shaped(family, replacement, []), do: {:shaped, family, replacement}
  defp shaped(family, replacement, originals), do: {:shaped, family, replacement, originals}

  # One shape of answer for the two kinds of family. A lossy family that
  # answers without its originals has produced a result nothing can redeem,
  # and is rejected here rather than trusted.
  defp normalize({:ok, shaped, originals}, _family) when is_list(originals),
    do: {:ok, shaped, originals}

  defp normalize({:ok, shaped}, family) do
    if lossy?(family) do
      rejected(family.family(), :no_originals)
      :skip
    else
      {:ok, shaped, []}
    end
  end

  defp normalize(other, _family), do: other

  # The lossy contract, checked on the replacement bytes themselves: every
  # original's marker is the hash of that original (identity) and appears
  # in what goes upstream (redeemability). The store is the third check and
  # happens per turn, in `collect/5`.
  defp redeemable(_replacement, [], _family), do: :ok

  defp redeemable(replacement, originals, family) do
    present = Marker.scan(replacement)

    Enum.find_value(originals, :ok, fn {marker, original} ->
      cond do
        not Marker.identifies?(marker, original) -> {:error, :identity}
        marker not in present -> {:error, :no_marker}
        true -> nil
      end
    end)
    |> case do
      :ok ->
        :ok

      {:error, reason} ->
        rejected(family.family(), reason)
        {:error, reason}
    end
  end

  # Which families are worth asking about this block, in the allowlist's own
  # order. `Ixway.Shape.Classify` returns exactly one verdict for a text, so
  # only families that claim that verdict can be applicable — asking families
  # with other claims is a whole-text scan that can only answer "no". Multiple
  # families may share one claim and remain in allowlist order (lossless first,
  # then lossy). Classifying once and filtering on the claim is the same set of
  # verdicts for a fraction of the work; the claim is a promise the family
  # makes (`Family.detects/0`) and `Ixway.Shape.FamilyClaimTest` holds it to it.
  #
  # A family that claims nothing is always offered — the test families key on
  # the value rather than the grammar, and so might a future real one.
  defp offer_to(families, value, kind) do
    case claimants(families) do
      [] ->
        families

      claimants ->
        case classifiable_text(value, kind) do
          nil -> families -- claimants
          text -> filter_by_claim(families, claimants, detection(text))
        end
    end
  end

  defp filter_by_claim(families, claimants, detected) do
    Enum.filter(families, fn family ->
      family not in claimants or detected in List.wrap(family.detects())
    end)
  end

  # Per cold block rather than hoisted per request: measured at 449ns for the
  # four shipped families, against a 2.5ms scan of the same body, and it runs
  # only on a memo miss. `Code.ensure_loaded?/1` and not `function_exported?/2`
  # alone, because the latter answers false for a module a release has not
  # loaded yet.
  defp claimants(families) do
    Enum.filter(families, fn family ->
      Code.ensure_loaded?(family) and function_exported?(family, :detects, 0) and
        not is_nil(family.detects())
    end)
  end

  # The text the claiming families would classify, extracted exactly as they
  # extract it themselves: the content when it is a string, and the single
  # text block's text when the content is the one-text-block array Claude
  # Code sends. Anything else has no text to classify, so the claimants are
  # not offered it — which is also what their own `applicable?/2` would say.
  defp classifiable_text(text, :string) when is_binary(text), do: text

  defp classifiable_text([%{"type" => "text", "text" => text}], :array) when is_binary(text),
    do: text

  defp classifiable_text(_value, _kind), do: nil

  defp config, do: Application.get_env(:ixway, __MODULE__, []) || []
end
