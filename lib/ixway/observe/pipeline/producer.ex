defmodule Ixway.Observe.Pipeline.Producer do
  @moduledoc """
  The GenStage producer feeding `Ixway.Observe.Pipeline`.

  Envelopes arrive from the request path as casts, not as demand — the relay
  emits when a request settles and must never wait for the observation plane
  to ask. So this buffers what arrives and dispatches against whatever
  demand exists.

  ## The queue is bounded, with a degrade-then-drop policy

  The original buffer called this queue "unbounded, deliberately", claiming it
  was bounded in practice by the capture size cap. That claim was false —
  the capture cap applies at write time, long after queueing, so
  every queued envelope pinned its full request and response bodies and a
  drain slower than arrival grew heap until the node OOMed, taking every
  in-flight relay down with the observations.

  So the queue now has two watermarks, in envelopes *and* retained bytes:

    * **degrade** — the request body and chunk timings are stripped from
      newly queued envelopes. Usage lives in the response body, so billing
      survives; what is sacrificed is replay fidelity (blocks, capture).
    * **drop** — the envelope is dropped loudly (`envelope_dropped`
      telemetry, reason `:queue_full`) and counted as settled so `sync/0`
      cannot hang. A dropped observation is losing money we already spent —
      but the alternative loses the observation *and* the proxy.

  Back-pressure still never reaches the hot path: `push/1` is a cast, and the
  policy runs here, not in the relay. `Ixway.Gateway.Admission` sheds new
  requests well before the drop watermark, so drops only happen when already
  admitted work outruns the drain. Watermarks live under
  `config :ixway, Ixway.Observe.Pipeline`.

  ## Shutdown

  Broadway's drain finishes the messages its processors and batcher already
  hold; it does not empty this queue. When the drain begins the consumers are
  cancelled, and an envelope still queued here — there is one only when the
  pipeline is behind — has nowhere to go. So the flush happens earlier:
  `Ixway.Drain` calls `Ixway.Observe.sync/1` while the endpoint still serves
  and this pipeline still demands, which empties this queue through the
  writer the ordinary way (ADR-0176). Whatever is still queued when this
  process stops is past that budget, and it is reported — an error log and
  `envelope_dropped` with reason `:shutdown` — rather than lost silently.
  """

  use GenStage

  require Logger

  alias Ixway.Observe.{Progress, Writer}
  alias Ixway.Operator.Settings

  # Broadway names its producer processes itself, and a process can hold only
  # one registered name — so instead of registering our own, we record the one
  # Broadway gave us. The request path resolves it from `:persistent_term`,
  # which reads an atom without copying: cheap enough for the hot path, where
  # asking Broadway for its topology per settled request would not be.
  @name_key {__MODULE__, :registered_name}

  defp publish_name do
    case Process.info(self(), :registered_name) do
      {:registered_name, name} when is_atom(name) -> :persistent_term.put(@name_key, name)
      _unregistered -> :ok
    end
  end

  defp whereis do
    case :persistent_term.get(@name_key, nil) do
      nil -> nil
      name -> Process.whereis(name)
    end
  end

  @doc false
  @spec push(envelope :: struct()) :: :ok
  @spec push(envelope :: struct(), already_emitted? :: boolean()) :: :ok
  def push(envelope, already_emitted? \\ false) do
    if not already_emitted?, do: Progress.emit()

    case whereis() do
      nil ->
        # The pipeline is down or still booting. Losing the observation is bad;
        # raising in the relay process is worse, and counting an accept
        # nothing will ever settle would wedge every later `sync/0`.
        :ok

      pid ->
        # Count accepted work in the caller, before its cast can be delayed.
        # This fixes the accepted cut; aggregate settlement is not a prefix
        # proof when later accepted work can finish ahead of earlier work.
        Progress.accept()
        GenStage.cast(pid, {:push, envelope})
    end
  end

  @doc false
  @spec identity() :: pid() | nil
  def identity, do: whereis()

  @doc "How many envelopes are buffered and undispatched."
  @spec queued() :: non_neg_integer()
  def queued do
    case whereis() do
      nil -> 0
      pid -> GenStage.call(pid, :queued)
    end
  end

  @handler_id "ixway-observe-pipeline"

  @doc """
  The telemetry handler id under which the running producer attaches the
  observe emission handler to `Ixway.Observe.event/0`.

  Exported so out-of-band tooling — `mix bench.overhead`, which detaches the
  observation plane to measure the relay hot path in isolation — targets the
  id that is actually attached rather than a hardcoded copy. The copy drifted
  once (the original buffer's `"ixway-observe-buffer"`), the detach's `{:error,
  :not_found}` was ignored, and the bench silently measured the whole
  pipeline.
  """
  @spec telemetry_handler_id() :: String.t()
  def telemetry_handler_id, do: @handler_id

  @impl true
  def init(_opts) do
    Progress.setup()
    publish_name()
    Writer.register_source(self())

    # Attached here rather than in the Broadway module so the handler's
    # lifetime matches the process that owns the queue it feeds.
    attached =
      :telemetry.attach(@handler_id, Ixway.Observe.event(), &Ixway.Observe.handle_event/4, nil)

    Process.flag(:trap_exit, true)

    # No `:dispatcher` — Broadway chooses its own and rejects an override.
    {:producer, %{queue: :queue.new(), size: 0, bytes: 0, demand: 0, attached: attached == :ok}}
  end

  # Detaches only a handler this process attached: one that found the id
  # taken would otherwise take the running pipeline's handler down with it.
  @impl true
  def terminate(_reason, state) do
    if Map.get(state, :attached, false), do: :telemetry.detach(@handler_id)
    report_unsent(state)
    state
  end

  defp report_unsent(%{size: 0}), do: :ok

  defp report_unsent(%{size: size}) do
    Logger.error(
      "observe pipeline stopped with #{size} settlements still queued; " <>
        "they were not written (the shutdown flush ran out of time)"
    )

    :telemetry.execute([:ixway, :observe, :envelope_dropped], %{count: size}, %{
      reason: :shutdown
    })

    # As for any drop: counted settled, so nothing waiting on `sync/0` hangs.
    Writer.failed(size)
  end

  @impl true
  def handle_cast({:push, envelope}, state) do
    bytes = envelope_bytes(envelope)
    limits = limits()

    cond do
      state.size >= limits.max_envelopes or state.bytes + bytes > limits.max_bytes ->
        # Hard cap. Counted as settled via the Writer so waiters wake; a
        # skipped counter turns Observe.sync/0 into a hang.
        :telemetry.execute([:ixway, :observe, :envelope_dropped], %{count: 1}, %{
          reason: :queue_full
        })

        Writer.failed(1)
        {:noreply, [], state}

      state.size >= limits.degrade_envelopes or state.bytes + bytes > limits.degrade_bytes ->
        :telemetry.execute([:ixway, :observe, :envelope_degraded], %{count: 1}, %{})
        enqueue(state, shed(envelope))

      true ->
        enqueue(state, envelope)
    end
  end

  @impl true
  def handle_demand(incoming, state), do: dispatch(%{state | demand: state.demand + incoming})

  @impl true
  def handle_call(:queued, _from, state), do: {:reply, state.size, [], state}

  # The marker rides the capture context rather than a new envelope field:
  # the struct sits on the BEAM flatmap boundary (see `Envelope`). Settlement
  # writes it to `gateway_requests.request_body_shed`, so a row with usage and
  # no walked blocks can say why — a nil body alone also means "no body".
  defp shed(envelope) do
    session = Map.put(envelope.session || %{}, :request_body_shed, true)
    %{envelope | request_body: nil, chunk_timings: [], session: session}
  end

  defp enqueue(state, envelope) do
    bytes = envelope_bytes(envelope)

    dispatch(%{
      state
      | queue: :queue.in({envelope, bytes}, state.queue),
        size: state.size + 1,
        bytes: state.bytes + bytes
    })
  end

  # The two fields that can be large; everything else on an envelope is
  # scalars and small maps. Bodies are refc binaries, so this measures what
  # the queue *pins*, not what it copies.
  defp envelope_bytes(envelope) do
    body_size(envelope.request_body) + body_size(envelope.response_body)
  end

  defp body_size(body) when is_binary(body), do: byte_size(body)
  defp body_size(_body), do: 0

  defp limits do
    %{
      degrade_envelopes: Settings.value!("observe.degrade_queue_envelopes"),
      degrade_bytes: Settings.value!("observe.degrade_queue_bytes"),
      max_envelopes: Settings.value!("observe.max_queue_envelopes"),
      max_bytes: Settings.value!("observe.max_queue_bytes")
    }
  end

  defp dispatch(state) do
    take = min(state.demand, state.size)
    {taken, taken_bytes, queue} = take_from(state.queue, take, [], 0)

    {:noreply, Enum.reverse(taken),
     %{
       state
       | queue: queue,
         size: state.size - take,
         bytes: state.bytes - taken_bytes,
         demand: state.demand - take
     }}
  end

  defp take_from(queue, 0, acc, bytes), do: {acc, bytes, queue}

  defp take_from(queue, count, acc, bytes) do
    {{:value, {item, item_bytes}}, rest} = :queue.out(queue)
    take_from(rest, count - 1, [item | acc], bytes + item_bytes)
  end

  @doc false
  # Broadway needs a transformer to wrap raw producer events as messages.
  @spec transform(event :: term(), opts :: keyword()) :: Broadway.Message.t()
  def transform(event, _opts) do
    %Broadway.Message{data: event, acknowledger: Broadway.NoopAcknowledger.init()}
  end
end
