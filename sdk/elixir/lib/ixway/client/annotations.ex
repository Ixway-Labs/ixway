defmodule Ixway.Client.Annotations do
  @moduledoc """
  Bounded, serialized delivery of ixway outcomes, feedback, and artifact metadata.

  Start one client under your supervision tree, enqueue annotations from the
  application, and call `flush/2` before a short-lived process exits. Delivery
  is single-flight and bounded by `:max_queue`; failures are returned by the
  next flush so callers can retry using the same idempotency keys.
  """

  use GenServer

  alias Ixway.Client.Annotations.ReqTransport
  alias Ixway.Client.Observe

  @sources ~w(human deterministic business_system model_judge ixway_inferred)
  @paths %{
    outcome: "/api/telemetry/outcomes",
    feedback: "/api/telemetry/feedback",
    artifact: "/api/telemetry/artifacts"
  }
  @option_keys ~w(trace_id span_id name value eligible source_kind rubric_name rubric_version idempotency_key unit evidence_ref score label comment kind uri content_sha256 metadata observed_at)a

  @derive {Inspect,
           only: [
             :endpoint,
             :batch_size,
             :max_queue,
             :flush_interval,
             :queue_size,
             :inflight,
             :timer,
             :transport,
             :waiters,
             :error
           ]}
  defstruct endpoint: nil,
            credential: nil,
            batch_size: 20,
            max_queue: 1_000,
            flush_interval: 1_000,
            queue: :queue.new(),
            queue_size: 0,
            inflight: nil,
            timer: nil,
            transport: {ReqTransport, [timeout: 10_000]},
            waiters: [],
            error: nil

  @typedoc "Private delivery state. Callers interact with the client through its server reference."
  @opaque t() :: %__MODULE__{
            endpoint: String.t(),
            credential: String.t(),
            batch_size: pos_integer(),
            max_queue: pos_integer(),
            flush_interval: pos_integer(),
            queue: :queue.queue({String.t(), map()}),
            queue_size: non_neg_integer(),
            inflight: {reference(), reference(), pos_integer()} | nil,
            timer: reference() | nil,
            transport: {module(), term()},
            waiters: [GenServer.from()],
            error: term()
          }

  @typedoc "A running annotation client."
  @type server() :: GenServer.server()
  @typedoc "A field validation error, or a missing active span when no trace ID was supplied."
  @type payload_error() ::
          {atom(), :invalid | :required | :too_large | :unknown} | :no_active_span

  @doc "Starts a supervised annotation client."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options) do
    {gen_options, options} = Keyword.split(options, [:name])
    GenServer.start_link(__MODULE__, options, gen_options)
  end

  @doc "Enqueues a named outcome after validating the server contract."
  @spec record_outcome(server(), keyword()) :: :ok | {:error, term()}
  def record_outcome(server, options) do
    enqueue_payload(server, :outcome, outcome_payload(options))
  end

  @doc "Enqueues human, deterministic, business-system, or model feedback."
  @spec record_feedback(server(), keyword()) :: :ok | {:error, term()}
  def record_feedback(server, options) do
    enqueue_payload(server, :feedback, feedback_payload(options))
  end

  @doc "Enqueues artifact metadata; artifact content is never uploaded."
  @spec record_artifact(server(), keyword()) :: :ok | {:error, term()}
  def record_artifact(server, options) do
    enqueue_payload(server, :artifact, artifact_payload(options))
  end

  @doc "Waits until every annotation queued before the call has settled."
  @spec flush(server(), timeout()) :: :ok | {:error, term()}
  def flush(server, timeout \\ 30_000), do: GenServer.call(server, :flush, timeout)

  @doc "Flushes and then stops the client."
  @spec close(server(), timeout()) :: :ok | {:error, term()}
  def close(server, timeout \\ 30_000) do
    result = flush(server, timeout)
    GenServer.stop(server)
    result
  end

  @doc "Builds and validates an outcome payload without enqueueing it."
  @spec outcome_payload(keyword()) :: {:ok, map()} | {:error, payload_error()}
  def outcome_payload(options) do
    with :ok <- known_options(options),
         {:ok, trace_id} <- trace_id(options),
         {:ok, name} <- required_string(options, :name, 255),
         {:ok, value} <- outcome_value(options),
         {:ok, eligible} <- required_boolean(options, :eligible),
         {:ok, source} <- source(options),
         {:ok, rubric_name} <- required_string(options, :rubric_name, 255),
         {:ok, rubric_version} <- required_string(options, :rubric_version, 255),
         {:ok, idempotency_key} <- required_string(options, :idempotency_key, 255),
         {:ok, unit} <- optional_string(options, :unit, 4_096),
         {:ok, evidence_ref} <- optional_string(options, :evidence_ref, 4_096),
         {:ok, observed_at} <- observed_at(options) do
      {:ok,
       compact(%{
         "trace_id" => trace_id,
         "name" => name,
         "value" => value,
         "eligible" => eligible,
         "source_kind" => source,
         "rubric_name" => rubric_name,
         "rubric_version" => rubric_version,
         "idempotency_key" => idempotency_key,
         "unit" => unit,
         "evidence_ref" => evidence_ref,
         "observed_at" => observed_at
       })}
    end
  end

  @doc "Builds and validates a feedback payload without enqueueing it."
  @spec feedback_payload(keyword()) :: {:ok, map()} | {:error, payload_error()}
  def feedback_payload(options) do
    with :ok <- known_options(options),
         {:ok, trace_id} <- trace_id(options),
         {:ok, span_id} <- optional_hex(options, :span_id, 16),
         {:ok, name} <- required_string(options, :name, 255),
         {:ok, source} <- source(options),
         {:ok, score} <- optional_score(options),
         {:ok, label} <- optional_string(options, :label, 4_096),
         {:ok, comment} <- optional_string(options, :comment, 4_096),
         {:ok, rubric_version} <- optional_string(options, :rubric_version, 4_096),
         {:ok, idempotency_key} <- required_string(options, :idempotency_key, 255),
         {:ok, observed_at} <- observed_at(options) do
      {:ok,
       compact(%{
         "trace_id" => trace_id,
         "span_id" => span_id,
         "name" => name,
         "source_kind" => source,
         "score" => score,
         "label" => label,
         "comment" => comment,
         "rubric_version" => rubric_version,
         "idempotency_key" => idempotency_key,
         "observed_at" => observed_at
       })}
    end
  end

  @doc "Builds and validates an artifact-metadata payload without enqueueing it."
  @spec artifact_payload(keyword()) :: {:ok, map()} | {:error, payload_error()}
  def artifact_payload(options) do
    with :ok <- known_options(options),
         {:ok, trace_id} <- trace_id(options),
         {:ok, span_id} <- optional_hex(options, :span_id, 16),
         {:ok, name} <- required_string(options, :name, 255),
         {:ok, kind} <- required_string(options, :kind, 255),
         {:ok, uri} <- optional_string(options, :uri, 4_096),
         {:ok, content_hash} <- optional_hex(options, :content_sha256, 64),
         {:ok, metadata} <- metadata(options),
         {:ok, idempotency_key} <- required_string(options, :idempotency_key, 255),
         {:ok, observed_at} <- observed_at(options) do
      {:ok,
       compact(%{
         "trace_id" => trace_id,
         "span_id" => span_id,
         "name" => name,
         "kind" => kind,
         "uri" => uri,
         "content_sha256" => content_hash,
         "metadata" => metadata,
         "idempotency_key" => idempotency_key,
         "observed_at" => observed_at
       })}
    end
  end

  @impl true
  def init(options) do
    with {:ok, endpoint} <- start_string(options, :endpoint),
         {:ok, credential} <- start_string(options, :credential),
         {:ok, batch_size} <- positive_option(options, :batch_size, 20),
         {:ok, max_queue} <- positive_option(options, :max_queue, 1_000),
         {:ok, flush_interval} <- positive_option(options, :flush_interval, 1_000),
         {:ok, transport} <- transport(options) do
      {:ok,
       %__MODULE__{
         endpoint: String.trim_trailing(endpoint, "/"),
         credential: credential,
         batch_size: batch_size,
         max_queue: max_queue,
         flush_interval: flush_interval,
         transport: transport
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:enqueue, path, payload}, _from, state) do
    outstanding = state.queue_size + inflight_size(state.inflight)

    if outstanding >= state.max_queue do
      {:reply, {:error, :queue_full}, state}
    else
      state =
        state
        |> enqueue(path, payload)
        |> dispatch_if_ready()

      {:reply, :ok, state}
    end
  end

  def handle_call(:flush, from, state) do
    state = %{state | waiters: [from | state.waiters]}
    {:noreply, state |> dispatch(true) |> reply_waiters_if_idle()}
  end

  @impl true
  def handle_info(:flush_interval, state) do
    {:noreply, state |> Map.put(:timer, nil) |> dispatch(true)}
  end

  def handle_info(
        {:delivery_complete, reference, result},
        %{inflight: {reference, monitor, _size}} = state
      ) do
    Process.demonitor(monitor, [:flush])

    state =
      state
      |> Map.put(:inflight, nil)
      |> remember_error(result)
      |> dispatch_if_ready_or_waiting()
      |> reply_waiters_if_idle()

    {:noreply, state}
  end

  def handle_info(
        {:DOWN, monitor, :process, _pid, reason},
        %{inflight: {_reference, monitor, _size}} = state
      ) do
    state =
      state
      |> Map.put(:inflight, nil)
      |> remember_error({:error, {:delivery_process, reason}})
      |> dispatch_if_ready_or_waiting()
      |> reply_waiters_if_idle()

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp enqueue_payload(_server, _kind, {:error, _reason} = error), do: error

  defp enqueue_payload(server, kind, {:ok, payload}) do
    GenServer.call(server, {:enqueue, Map.fetch!(@paths, kind), payload})
  end

  defp enqueue(state, path, payload) do
    state
    |> Map.put(:queue, :queue.in({path, payload}, state.queue))
    |> Map.update!(:queue_size, &(&1 + 1))
    |> schedule_timer()
  end

  defp dispatch_if_ready(%{queue_size: size, batch_size: batch_size} = state)
       when size >= batch_size,
       do: dispatch(state, false)

  defp dispatch_if_ready(state), do: state

  defp dispatch_if_ready_or_waiting(%{waiters: [_ | _]} = state), do: dispatch(state, true)
  defp dispatch_if_ready_or_waiting(state), do: dispatch_if_ready(state)

  defp dispatch(%{inflight: {_reference, _monitor, _size}} = state, _force), do: state
  defp dispatch(%{queue_size: 0} = state, _force), do: state

  defp dispatch(%{queue_size: size, batch_size: batch_size} = state, force)
       when force or size >= batch_size do
    {batch, queue} = take_batch(state.queue, batch_size, [])
    state = cancel_timer(state)
    parent = self()
    reference = make_ref()
    transport = state.transport
    endpoint = state.endpoint
    credential = state.credential

    {_pid, monitor} =
      spawn_monitor(fn ->
        result = deliver(batch, endpoint, credential, transport)
        send(parent, {:delivery_complete, reference, result})
      end)

    remaining = size - length(batch)

    %{
      state
      | queue: queue,
        queue_size: remaining,
        inflight: {reference, monitor, length(batch)}
    }
    |> schedule_timer()
  end

  defp dispatch(state, _force), do: state

  defp deliver(batch, endpoint, credential, {module, options}) do
    Enum.reduce_while(batch, :ok, fn {path, payload}, :ok ->
      result =
        try do
          module.post(endpoint, credential, path, payload, options)
        rescue
          exception -> {:error, {:transport, Exception.message(exception)}}
        catch
          kind, reason -> {:error, {:transport, {kind, reason}}}
        end

      case result do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp take_batch(queue, 0, batch), do: {Enum.reverse(batch), queue}

  defp take_batch(queue, remaining, batch) do
    case :queue.out(queue) do
      {{:value, entry}, rest} -> take_batch(rest, remaining - 1, [entry | batch])
      {:empty, rest} -> {Enum.reverse(batch), rest}
    end
  end

  defp schedule_timer(%{timer: nil, queue_size: size} = state) when size > 0 do
    %{state | timer: Process.send_after(self(), :flush_interval, state.flush_interval)}
  end

  defp schedule_timer(state), do: state

  defp cancel_timer(%{timer: nil} = state), do: state

  defp cancel_timer(%{timer: timer} = state) do
    _cancelled? = Process.cancel_timer(timer)
    %{state | timer: nil}
  end

  defp remember_error(state, :ok), do: state
  defp remember_error(%{error: nil} = state, {:error, reason}), do: %{state | error: reason}
  defp remember_error(state, {:error, _reason}), do: state

  defp reply_waiters_if_idle(%{queue_size: 0, inflight: nil, waiters: waiters} = state)
       when waiters != [] do
    result = if state.error == nil, do: :ok, else: {:error, state.error}
    Enum.each(waiters, &GenServer.reply(&1, result))
    %{state | waiters: [], error: nil}
  end

  defp reply_waiters_if_idle(state), do: state

  defp inflight_size(nil), do: 0
  defp inflight_size({_reference, _monitor, size}), do: size

  defp known_options(options) when is_list(options) do
    case Enum.find(Keyword.keys(options), &(&1 not in @option_keys)) do
      nil -> :ok
      field -> {:error, {field, :unknown}}
    end
  end

  defp known_options(_options), do: {:error, {:options, :invalid}}

  defp trace_id(options) do
    case Keyword.fetch(options, :trace_id) do
      {:ok, value} -> validate_hex(value, :trace_id, 32)
      :error -> Observe.current_trace_id()
    end
  end

  defp optional_hex(options, field, length) do
    case Keyword.get(options, field) do
      nil -> {:ok, nil}
      value -> validate_hex(value, field, length)
    end
  end

  defp validate_hex(value, field, length) when is_binary(value) and byte_size(value) == length do
    case Base.decode16(value, case: :mixed) do
      {:ok, decoded} when decoded != <<0::size(length * 4)>> -> {:ok, String.downcase(value)}
      _invalid -> {:error, {field, :invalid}}
    end
  end

  defp validate_hex(_value, field, _length), do: {:error, {field, :invalid}}

  defp required_string(options, field, max) do
    case Keyword.get(options, field) do
      value when is_binary(value) and value != "" and byte_size(value) <= max -> {:ok, value}
      value when is_binary(value) and byte_size(value) > max -> {:error, {field, :too_large}}
      _invalid -> {:error, {field, :required}}
    end
  end

  defp optional_string(options, field, max) do
    case Keyword.get(options, field) do
      nil -> {:ok, nil}
      value when is_binary(value) and byte_size(value) <= max -> {:ok, value}
      value when is_binary(value) -> {:error, {field, :too_large}}
      _invalid -> {:error, {field, :invalid}}
    end
  end

  defp outcome_value(options) do
    case Keyword.fetch(options, :value) do
      {:ok, value} -> validate_outcome_value(value)
      :error -> {:error, {:value, :required}}
    end
  end

  defp validate_outcome_value(value) when is_boolean(value) or is_number(value),
    do: {:ok, value}

  defp validate_outcome_value(value) when is_binary(value) and byte_size(value) <= 4_096,
    do: {:ok, value}

  defp validate_outcome_value(value) when is_binary(value), do: {:error, {:value, :too_large}}

  defp validate_outcome_value(value) when is_map(value) or is_list(value),
    do: bounded_json(value, :value)

  defp validate_outcome_value(_invalid), do: {:error, {:value, :invalid}}

  defp required_boolean(options, field) do
    case Keyword.fetch(options, field) do
      {:ok, value} when is_boolean(value) -> {:ok, value}
      :error -> {:error, {field, :required}}
      {:ok, _invalid} -> {:error, {field, :invalid}}
    end
  end

  defp source(options) do
    value = options |> Keyword.get(:source_kind) |> string_value()
    if value in @sources, do: {:ok, value}, else: {:error, {:source_kind, :invalid}}
  end

  defp optional_score(options) do
    case Keyword.get(options, :score) do
      nil -> {:ok, nil}
      value when is_integer(value) or is_float(value) -> {:ok, value}
      value when is_binary(value) -> validate_score_string(value)
      _invalid -> {:error, {:score, :invalid}}
    end
  end

  defp validate_score_string(value) do
    case Float.parse(value) do
      {_number, ""} -> {:ok, value}
      _invalid -> {:error, {:score, :invalid}}
    end
  end

  defp metadata(options) do
    case Keyword.get(options, :metadata, %{}) do
      value when is_map(value) -> bounded_json(value, :metadata)
      _invalid -> {:error, {:metadata, :invalid}}
    end
  end

  defp bounded_json(value, field) do
    case Jason.encode(value) do
      {:ok, encoded} when byte_size(encoded) <= 16_384 -> {:ok, value}
      {:ok, _encoded} -> {:error, {field, :too_large}}
      {:error, _reason} -> {:error, {field, :invalid}}
    end
  end

  defp observed_at(options) do
    case Keyword.get(options, :observed_at) do
      nil -> {:ok, nil}
      %DateTime{} = value -> {:ok, DateTime.to_iso8601(value)}
      value when is_binary(value) -> validate_datetime(value)
      _invalid -> {:error, {:observed_at, :invalid}}
    end
  end

  defp validate_datetime(value) do
    case DateTime.from_iso8601(value) do
      {:ok, _datetime, _offset} -> {:ok, value}
      {:error, _reason} -> {:error, {:observed_at, :invalid}}
    end
  end

  defp compact(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  defp string_value(value) when is_atom(value), do: Atom.to_string(value)
  defp string_value(value) when is_binary(value), do: value
  defp string_value(_value), do: nil

  defp start_string(options, field) do
    case Keyword.get(options, field) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _invalid -> {:error, {field, :required}}
    end
  end

  defp positive_option(options, field, default) do
    case Keyword.get(options, field, default) do
      value when is_integer(value) and value > 0 -> {:ok, value}
      _invalid -> {:error, {field, :invalid}}
    end
  end

  defp transport(options) do
    case Keyword.get(options, :transport, {ReqTransport, [timeout: 10_000]}) do
      {module, transport_options} when is_atom(module) -> {:ok, {module, transport_options}}
      _invalid -> {:error, {:transport, :invalid}}
    end
  end
end
