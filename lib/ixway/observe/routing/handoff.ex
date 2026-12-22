defmodule Ixway.Observe.Routing.Handoff do
  @moduledoc """
  What a deferred routing judge reads, projected from the bytes settlement
  holds and handed to the judge in memory (ADR-0283).

  System One, the deferred classifier, deferred escalation and the External
  advisory all judge a request after it settles. Each used to read that
  request back from storage: its raw capture, or the text of its accreted
  blocks. With capture off neither exists, so every judgment came back
  unavailable and every profile fell back to declared order.

  The bytes are in hand at settlement whether or not policy keeps them.
  `offer/4` runs in `Ixway.Observe.Settlement.prepare/1` and builds only the
  bounded, redacted projections the request's routing profile will read:

    * `:task` — System One's ask (`Ixway.Gateway.Routing.SystemOne.Input`),
      which a Task intent judge's `kind` question reads as well (ADR-0287)
    * `:ask` — the classifier's ask (`Ixway.Gateway.Routing.Classifier.Ask`)
    * `:answer` — the ask and the finished answer
      (`Ixway.Observe.Routing.Escalation.Answer`), for System One's answer
      purpose and for escalation
    * `:thread` — the open turn's messages
      (`Ixway.Observe.Routing.External.ThreadProjector.from_blocks/1`)

  `put/2` holds them in a node-local table once the ledger row exists, and
  each judge's projector reads `fetch/2` before it falls back to storage. A
  stored projection is the same function over the same bytes, so a request
  judged either way reads the same thing.

  ## Nothing is written down

  The table lives in memory only, never in Postgres and never in an Oban
  job's arguments: a persisted projection would be time-boxed content
  retention under another name. Entries expire after
  #{div(600_000, 60_000)} minutes, the table holds at most #{2_000} of them
  in #{div(67_108_864, 1_048_576)} MB, and an offer over
  #{div(1_048_576, 1_048_576)} MB is not held. An offer that does not fit is
  refused, not queued, and its judge falls back to storage: with capture off
  that judgment is recorded as unavailable, as every one was before.

  ## Privacy

  Private traffic (ADR-0280) is offered nothing, and `fetch/2` rechecks the
  request's current key and project privacy before returning anything, so a
  key made private after its request settled is not judged from memory.

  ## Across nodes

  A judge job can run on a node other than the one that settled its
  request. A local miss then asks each connected peer once, off the request
  path, with a short timeout. It is one lookup per judgment, not a signal
  per request.
  """

  use GenServer

  require Logger

  alias Ixway.Gateway.Key
  alias Ixway.Gateway.Registry
  alias Ixway.Gateway.Routing.{Classifier, Escalation, External, SystemOne, TaskIntent}
  alias Ixway.Gateway.Routing.Classifier.Ask
  alias Ixway.Gateway.Routing.SystemOne.Input
  alias Ixway.Observe.Extract.Eligibility
  alias Ixway.Observe.Routing.Escalation.Answer
  alias Ixway.Observe.Routing.External.ThreadProjector

  @table __MODULE__
  @ttl_ms 600_000
  @max_entries 2_000
  @max_entry_bytes 1_048_576
  @max_table_bytes 67_108_864
  @sweep_ms 30_000
  @peer_timeout_ms 500

  @type kind :: :task | :ask | :answer | :thread
  @type offer :: %{optional(kind()) => term()}

  @answer_fields ~w(interrupted ingress_dialect request_class status http_status stream)a

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(_opts) do
    :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    schedule_sweep()
    {:ok, %{}}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    now = now()
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", now}], [true]}])
    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_ms)

  @doc """
  The projections this settled request's routing profile reads, or nil.

  Nil for private traffic, an undecodable body, a request no deferred judge
  reads, or a profile that is no longer configured. Never raises: a body a
  projection cannot read costs that projection, never the ledger row.
  """
  @spec offer(
          decision :: map() | nil,
          key :: Key.t() | nil,
          body :: map() | nil,
          bytes :: %{
            request_body: binary() | nil,
            response_body: binary() | nil,
            blocks: list(),
            fields: map()
          }
        ) :: offer() | nil
  def offer(decision, key, body, bytes)

  def offer(%{intent: intent} = decision, key, body, bytes)
      when is_binary(intent) and is_map(body) do
    if private?(key) do
      nil
    else
      case kinds(decision) do
        [] -> nil
        kinds -> Map.new(kinds, &{&1, project(&1, body, bytes)})
      end
    end
  rescue
    error ->
      Logger.warning("routing handoff could not project: #{Exception.message(error)}")
      nil
  end

  def offer(_decision, _key, _body, _bytes), do: nil

  defp private?(nil), do: false
  defp private?(key), do: Key.private?(key)

  # Read from the profile's current configuration, which is what the judge
  # worker reads when it runs.
  defp kinds(decision) do
    observer = if observer?(decision), do: [:task, :answer], else: []

    strategy =
      case Registry.intent(decision.intent) do
        {:ok, %{strategy: {module, opts}}} -> strategy_kinds(module, opts)
        _unknown -> []
      end

    Enum.uniq(observer ++ strategy)
  end

  defp observer?(%{feature_values: values}) when is_map(values),
    do: Map.has_key?(values, :system_one_observer) or Map.has_key?(values, "system_one_observer")

  defp observer?(_decision), do: false

  defp strategy_kinds(SystemOne, opts) do
    case to_string(Keyword.get(opts, :purpose, "answer")) do
      "task" -> [:task]
      "answer" -> [:task, :answer]
      _combined -> [:task, :answer]
    end
  end

  defp strategy_kinds(Classifier, opts),
    do: if(Keyword.get(opts, :call, :deferred) == :deferred, do: [:ask], else: [])

  defp strategy_kinds(Escalation, opts),
    do: if(Keyword.get(opts, :call, :off) == :deferred, do: [:answer], else: [])

  defp strategy_kinds(External, opts),
    do: if(Keyword.get(opts, :call, :advisory) == :advisory, do: [:thread], else: [])

  defp strategy_kinds(TaskIntent, opts) do
    if is_binary(opts[:judge]) and to_string(Keyword.get(opts, :discovery, "deferred")) != "off",
      do: [:task],
      else: []
  end

  defp strategy_kinds(_module, _opts), do: []

  defp project(:task, body, _bytes), do: Input.ask(body)
  defp project(:ask, body, _bytes), do: Ask.from_body(body)

  defp project(:answer, _body, bytes) do
    request = Map.take(bytes.fields, @answer_fields)
    capture = %{request_body: bytes.request_body, response_body: bytes.response_body}
    Answer.from_capture(request, capture)
  end

  defp project(:thread, _body, bytes), do: ThreadProjector.from_blocks(bytes.blocks)

  @doc """
  Holds `offer` for the request whose ledger row now exists. Refused, not
  queued, when the table is full or the offer is too large.
  """
  @spec put(offer :: offer() | nil, request_id :: binary()) :: :ok | :none | :refused
  def put(nil, _request_id), do: :none

  def put(offer, request_id) do
    id = normalize(request_id)
    offer = with_request_id(offer, id)

    cond do
      :ets.info(@table, :size) >= @max_entries ->
        refused(:full)

      :ets.info(@table, :memory) * :erlang.system_info(:wordsize) >= @max_table_bytes ->
        refused(:full)

      :erlang.external_size(offer) > @max_entry_bytes ->
        refused(:too_large)

      true ->
        :ets.insert(@table, {id, offer, now() + @ttl_ms})
        :ok
    end
  rescue
    ArgumentError -> :none
  end

  defp with_request_id(%{answer: {:ok, answer}} = offer, id),
    do: %{offer | answer: {:ok, %{answer | request_id: id}}}

  defp with_request_id(offer, _id), do: offer

  defp refused(reason) do
    :telemetry.execute([:ixway, :observe, :routing, :handoff, :refused], %{count: 1}, %{
      reason: reason
    })

    :refused
  end

  @doc """
  The projection of `kind` held for `request_id`: here, or on a connected
  peer. `{:ok, result}` carries the projector's own result, an error
  included, so a judge records why the bytes could not be read rather than
  that they were missing. `:miss` when nothing is held, or the request's
  traffic is now private.
  """
  @spec fetch(request_id :: binary(), kind :: kind()) :: {:ok, term()} | :miss
  def fetch(request_id, kind) do
    id = normalize(request_id)

    with false <- Eligibility.private_request?(id),
         {:ok, result} <- local_or_peer(id, kind) do
      {:ok, result}
    else
      _ -> :miss
    end
  end

  defp local_or_peer(id, kind) do
    case local(id, kind) do
      {:ok, result} -> {:ok, result}
      :miss -> peer(id, kind)
    end
  end

  @doc false
  @spec local(request_id :: binary(), kind :: kind()) :: {:ok, term()} | :miss
  def local(id, kind) do
    now = now()

    case :ets.lookup(@table, id) do
      [{^id, %{^kind => result}, expires}] when expires >= now -> {:ok, result}
      _ -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  defp peer(id, kind), do: Enum.find_value(Node.list(), :miss, &peer(&1, id, kind))

  defp peer(node, id, kind) do
    case :erpc.call(node, __MODULE__, :local, [id, kind], @peer_timeout_ms) do
      {:ok, result} -> {:ok, result}
      _miss -> nil
    end
  catch
    _kind, _reason -> nil
  end

  @doc false
  def reset, do: :ets.delete_all_objects(@table)

  defp normalize(<<_::binary-16>> = raw), do: Ecto.UUID.load!(raw)
  defp normalize(id) when is_binary(id), do: id

  defp now, do: System.monotonic_time(:millisecond)
end
