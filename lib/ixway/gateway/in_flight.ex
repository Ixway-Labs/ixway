defmodule Ixway.Gateway.InFlight do
  @moduledoc """
  Open-loop in-flight accounting: how many requests this node currently has
  outstanding against each backend (docs/local-inference-fleet.md).

  Gateway-owned counters describe work even when an engine has no queue or
  KV-pressure metric. They are immediate rather than scrape-delayed. Optional
  `Ixway.Gateway.EngineCapacity` observations add external engine pressure;
  absent fields stay unknown. `Ixway.Gateway.EnginePressure` uses fresh fields
  only for an explicitly enforced local-first preference, while Dispatch
  remains the hard admission authority.

  ## Leases, because a leaked counter is worse than no counter

  A backend whose count never returns to zero is permanently "saturated", and
  since saturation is what triggers diversion, a single leak silently and
  permanently reroutes every request away from a healthy backend. So a
  checkout is a **lease** held on behalf of the calling process and this server
  monitors that process: normal completion checks the lease in, and an abnormal
  exit — a client disconnect that takes the request process with it, a crash
  mid-relay — releases it on the `:DOWN`. Checking in twice is a no-op, so the
  monitor and an explicit `checkin/1` cannot double-release.

  ## Per-request reads are O(1), because routing reads them per candidate

  The lease table is keyed by the lease handle, which is the shape `checkin/1`
  needs. The readers ask per-backend questions, per candidate, on every
  request — `Ixway.Gateway.RoutingSnapshot` for every candidate and the plug
  again for every attempted one — so anything proportional to a backend's
  depth there turned load into a feedback loop: the more streams a cloud
  backend held, the slower every routing decision that considered it
  (milliseconds of added TTFT at 5–20k leases). So:

    * **`depth/1` and `input_tokens/1` are one lookup each.** The counter
      table holds running aggregates, `{backend_id, depth, input_tokens,
      opened}`, moved by one `:ets.update_counter/4` at checkout and one at
      checkin. A lease records the token estimate it added, so its checkin
      subtracts exactly that — floored at zero, like the depth — and the
      `:ets.take/2` in `checkin/1` is what makes a release happen once.
    * **The wait estimate is bounded, not O(depth).**
      `Ixway.Gateway.WaitEstimate` computes it exactly from lease ages only up
      to `WaitEstimate.exact_depth/0` leases; past that it reads a summary this
      server recomputes on a short tick (below). `opened` exists for that
      reader: the count of leases ever taken, so the difference between two
      reads is exactly the arrivals in between.

  ## The indexes are for the reads that are legitimately O(n)

    * **Per backend, an `ordered_set` keyed `{backend_id, started, lease}`.**
      Checkin deletes its own key in O(log n). The `duplicate_bag` this
      replaced kept every lease of a backend under one key, so its
      `delete_object/2` walked the whole bucket — ~120µs at 5k leases —
      under the one lock every checkout and checkin against that backend
      contended on. A select whose key pattern binds `backend_id` traverses
      only that backend's range of the tree, which is how `elapsed_ms/1`
      (the fleet page, the summary tick) and `elapsed_ms/2` (the exact wait
      path, capped) read it.
    * **Per owner pid, a `duplicate_bag`**, for the monitor's question: every
      lease of a process that just died. A process holds one or two leases,
      so its bucket is tiny.

  ## The summary tick

  A backend deeper than `WaitEstimate.exact_depth/0` gets its wait summary
  recomputed by this server every 200ms — O(its depth), off the request
  path, and only while some backend is that deep: the checkout that crosses
  the bound casts a request for an immediate summary, which also arms the
  tick, and a tick that finds nothing deep disarms it. An idle node therefore
  runs no timer at all. At 20k leases one summary walk is a few milliseconds
  of this process's time per tick; the request path reads the result in one
  lookup.

  ## It is also the only place that knows a request exists before it settles

  Everything durable leaves through one `Observe.emit/1` when a request
  finishes, so nothing downstream can say a request is *happening*. A lease
  carries the request's identity, and the open and the close are announced on
  `topic/0`.

  Announced from the **caller**, not from this server, and **node-locally**
  (`Phoenix.PubSub.local_broadcast/3`), so an announcement costs one local
  dispatch. Routing it through this singleton would make every request's
  announcement queue behind every other request's, and behind the monitor
  cleanup for every disconnect on the node. The server announces only the
  closes it performs itself, on the `:DOWN` path, where the caller no longer
  exists to do it.

  Node-local because nothing needs the per-request events elsewhere, and
  sending them everywhere cost every node about twice the *whole cluster's*
  request rate in `FleetDepth`, `TailDigest` and each open session page — so
  adding a node added work to all the others. Peers learn this node's depth
  from `Ixway.Gateway.FleetDepth`'s coalesced snapshots instead. The visible
  consequence is on dashboards: a page shows *pending* requests only for the
  node its socket is connected to — which is all `list/0` on mount ever showed
  — and another node's request appears when its settled row arrives on the
  settlement tail, which does cross the cluster. The request path stays off
  Postgres either way, because nothing here is durable: a page paints the
  pending request from an in-memory event and replaces it when the settled
  row arrives on the tail — the same id, because the id is minted at dispatch.

  ## Hot-path cost

  `checkout/3` is four ETS writes (one of them a single multi-op
  `update_counter`), a fifth when the lease names a model (the per-model
  counter, ADR-0272), an asynchronous cast, and — when the lease carries an
  entry — one local PubSub dispatch; `checkin/1` is the same shape in reverse.
  `depth/1` and `input_tokens/1` are one ETS read. Nothing on the request path
  calls into this GenServer synchronously, because a saturation counter that
  can block the relay would be a worse problem than the saturation it measures.
  """

  use GenServer

  alias Ixway.Gateway.{Capability, LatencyPredictor, Utilization, WaitEstimate}

  @counts __MODULE__.Counts
  @model_counts __MODULE__.ModelCounts
  @leases __MODULE__.Leases
  @by_backend __MODULE__.ByBackend
  @by_pid __MODULE__.ByPid
  @diverting __MODULE__.Diverting

  # How stale a deep backend's wait summary may be before the next recompute.
  # Short against generation times measured in seconds, so a summary is a
  # small fraction of one request's duration behind; long enough that a walk
  # over tens of thousands of leases costs this process a few percent of one
  # scheduler at worst. `WaitEstimate` corrects the figure for the arrivals
  # and the aging since, so a burst between ticks is still seen at once.
  @summary_ms 200

  @typedoc "An opaque lease handle. Hold it, then check it in."
  @opaque lease :: reference()

  @typedoc """
  What a page needs to paint a request that has not finished.

  `:input_tokens`, when it is a positive integer, is added to the backend's
  in-flight token total for the life of the lease.
  """
  @type entry :: %{
          :request_id => String.t(),
          :session_id => String.t() | nil,
          :requested_model => String.t() | nil,
          :resolved_model => String.t() | nil,
          :backend_id => String.t() | nil,
          :stream => boolean(),
          :started_at => DateTime.t(),
          optional(:virtual_key_id) => String.t() | nil,
          optional(:input_tokens) => non_neg_integer() | nil,
          optional(:max_output_tokens) => pos_integer() | nil
        }

  @doc """
  The topic carrying this node's request-open and request-close announcements.

  Node-local: a subscriber hears only the requests this node is proxying.
  """
  @spec topic() :: String.t()
  def topic, do: "gateway:inflight"

  @doc false
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Takes a lease against `backend_id` on behalf of the calling process.

  Returns a handle to pass to `checkin/1`. The lease is released
  automatically if the caller dies first.
  """
  @spec checkout(backend_id :: String.t(), entry :: entry() | nil, model :: String.t() | nil) ::
          lease() | nil
  def checkout(backend_id, entry \\ nil, model \\ nil) when is_binary(backend_id) do
    case take_lease(backend_id, entry, model) do
      nil ->
        nil

      lease ->
        announce(entry && {:request_started, entry})
        lease
    end
  end

  defp take_lease(backend_id, entry, model) do
    lease = make_ref()
    owner = self()
    started = System.monotonic_time(:millisecond)
    tokens = token_estimate(entry)
    :ets.insert(@leases, {lease, backend_id, owner, started, tokens, entry, model})
    count_model(backend_id, model, 1)
    :ets.insert(@by_backend, {{backend_id, started, lease}})
    :ets.insert(@by_pid, {owner, lease})

    [depth, _tokens, _opened] =
      :ets.update_counter(
        @counts,
        backend_id,
        [{2, 1}, {3, tokens}, {4, 1}],
        {backend_id, 0, 0, 0}
      )

    GenServer.cast(__MODULE__, {:watch, owner})
    summarize_if_deep(backend_id, depth)
    lease
  rescue
    ArgumentError ->
      # The tables are gone: this server has not started yet, or crashed, or a
      # release replaced it. Saturation accounting is an optimization and the
      # relay is the product, so degrade to "no signal" instead of failing a
      # request that would otherwise have been served perfectly well. Loudly,
      # because silently losing the only signal Ollama has is its own outage.
      unavailable()
  end

  defp token_estimate(%{input_tokens: tokens}) when is_integer(tokens) and tokens > 0, do: tokens
  defp token_estimate(_no_estimate), do: 0

  # Exactly one checkout observes the crossing — `update_counter` returns each
  # caller its own post-increment value — so the server is asked once per
  # crossing, not once per lease past the bound.
  defp summarize_if_deep(backend_id, depth) do
    if depth == WaitEstimate.exact_depth() + 1 do
      GenServer.cast(__MODULE__, {:summarize, backend_id})
    end

    :ok
  end

  @doc "Releases a lease. Safe to call more than once, and after the owner died."
  @spec checkin(lease() | nil) :: :ok
  def checkin(nil), do: :ok

  def checkin(lease) when is_reference(lease) do
    take_and_release(lease)
  rescue
    ArgumentError -> :ok
  end

  defp take_and_release(lease) do
    case :ets.take(@leases, lease) do
      [{^lease, backend_id, pid, started, tokens, entry, model}] ->
        :ets.delete(@by_backend, {backend_id, started, lease})
        count_model(backend_id, model, -1)
        :ets.delete_object(@by_pid, {pid, lease})
        :ets.update_counter(@counts, backend_id, release(tokens), {backend_id, 0, 0, 0})
        closed(entry)
        :ok

      [] ->
        :ok
    end
  end

  # The per-model counter (ADR-0272), floored at zero like the backend's. A
  # lease that names no model counts against no model.
  defp count_model(_backend_id, nil, _step), do: :ok

  defp count_model(backend_id, model, step) do
    key = {backend_id, model}
    op = if step > 0, do: {2, 1}, else: {2, -1, 0, 0}
    :ets.update_counter(@model_counts, key, op, {key, 0})
    :ok
  end

  # Floor at zero: a double release must never drive a counter negative,
  # which would read as "capacity available" forever. A lease with no token
  # estimate subtracts nothing *by omission* rather than by a zero decrement:
  # `update_counter` treats an increment of 0 as non-negative, so `{3, 0, 0,
  # 0}` would reset any positive token total on the backend to zero.
  defp release(0), do: [{2, -1, 0, 0}]
  defp release(tokens), do: [{2, -1, 0, 0}, {3, -tokens, 0, 0}]

  # Announced on release rather than only on settlement, because the two are
  # not the same event. A client that disconnects mid-relay takes the request
  # process with it: the lease is released by the monitor and no envelope is
  # ever emitted, so a page waiting for the settled row would hold a pending
  # request open forever.
  #
  # The whole entry rides on the close, not just the request id: a page
  # watching one session must be able to tell whose close this was without
  # reloading on every close on the node.
  defp closed(nil), do: :ok
  defp closed(%{} = entry), do: announce({:request_closed, entry})

  @doc """
  Every request this node currently has outstanding.

  Node-local by nature: the node proxying a request is the one that knows about
  it, and `topic/0` is node-local too. A page reads this on mount and follows
  `topic/0` afterwards, so on a cluster it shows the pending requests of the
  node it is connected to; another node's request appears when it settles.
  """
  @spec list() :: [entry()]
  def list do
    @leases
    |> :ets.tab2list()
    |> Enum.flat_map(fn
      {_lease, _backend, _pid, _started, _tokens, %{} = entry, _model} -> [entry]
      _without_entry -> []
    end)
    |> Enum.sort_by(& &1.started_at, {:desc, DateTime})
  rescue
    ArgumentError -> []
  end

  @doc """
  Every backend this node has outstanding requests against, with counts.

  Read by `Ixway.Gateway.FleetDepth`'s snapshot tick — the absolute-count
  broadcast that is the only way a peer learns this node's depth. Only
  nonzero depths appear; an empty map means an idle node.
  """
  @spec depths() :: %{optional(String.t()) => pos_integer()}
  def depths do
    @counts
    |> :ets.select([{{:"$1", :"$2", :_, :_}, [{:>, :"$2", 0}], [{{:"$1", :"$2"}}]}])
    |> Map.new()
  rescue
    ArgumentError -> %{}
  end

  @doc """
  Every backend and model this node has outstanding requests against, keyed
  `{backend_id, model}`. Only nonzero depths appear. `FleetDepth`'s snapshot
  carries these beside `depths/0`, so a per-model cap is cluster-true.
  """
  @spec model_depths() :: %{optional({String.t(), String.t()}) => pos_integer()}
  def model_depths do
    @model_counts
    |> :ets.select([{{:"$1", :"$2"}, [{:>, :"$2", 0}], [{{:"$1", :"$2"}}]}])
    |> Map.new()
  rescue
    ArgumentError -> %{}
  end

  @doc "How many requests this node has outstanding against `model` on `backend_id`."
  @spec model_depth(backend_id :: String.t(), model :: String.t()) :: non_neg_integer()
  def model_depth(backend_id, model) when is_binary(backend_id) and is_binary(model) do
    :ets.lookup_element(@model_counts, {backend_id, model}, 2, 0)
  rescue
    ArgumentError -> 0
  end

  @doc "How many requests this node currently has outstanding against `backend_id`."
  @spec depth(backend_id :: String.t()) :: non_neg_integer()
  def depth(backend_id) when is_binary(backend_id) do
    :ets.lookup_element(@counts, backend_id, 2, 0)
  rescue
    # Unknown, not idle. Zero is the honest degraded answer for a *depth*
    # reading, but callers deciding saturation must treat it as "no signal"
    # rather than "capacity available" — see unavailable?/0.
    ArgumentError -> 0
  end

  @doc """
  Estimated input tokens currently in flight against one backend.

  One lookup of a running total: each lease adds its entry's
  `:input_tokens` at checkout and subtracts the same amount at checkin.
  """
  @spec input_tokens(backend_id :: String.t()) :: non_neg_integer()
  def input_tokens(backend_id) when is_binary(backend_id) do
    :ets.lookup_element(@counts, backend_id, 3, 0)
  rescue
    ArgumentError -> 0
  end

  @doc """
  Bounded full-lease work for replica placement. Output is a caller's bound,
  not a count of remaining generated tokens. Missing bounds and a backend
  deeper than the cap report incomplete work, never a fabricated zero.
  """
  @spec work_summary(String.t(), pos_integer()) :: map()
  def work_summary(backend_id, at_most \\ 64) do
    spec = [{{{backend_id, :_, :"$1"}}, [], [:"$1"]}]

    case bounded(:ets.select(@by_backend, spec, at_most + 1), [], at_most) do
      {:ok, leases} ->
        Enum.reduce(
          leases,
          %{"complete" => true, "input_tokens" => 0, "output_token_bound" => 0},
          &accumulate_lease_work/2
        )

      :more ->
        %{"complete" => false, "reason" => "depth_exceeds_work_cap"}
    end
  rescue
    ArgumentError -> %{"complete" => false, "reason" => "accounting_unavailable"}
  end

  defp accumulate_lease_work(lease, work) do
    case :ets.lookup(@leases, lease) do
      [{^lease, _, _, _, tokens, %{} = entry, _}] -> add_entry_work(work, tokens, entry)
      [{^lease, _, _, _, _, nil, _}] -> Map.put(work, "complete", false)
      [] -> work
    end
  end

  defp add_entry_work(work, tokens, entry) do
    input = Map.get(entry, :input_tokens)
    output = Map.get(entry, :max_output_tokens)
    input_known = is_integer(input) and input >= 0
    output_known = is_integer(output) and output > 0

    work
    |> Map.update!("input_tokens", &(&1 + tokens))
    |> Map.update!("output_token_bound", &(&1 + if(output_known, do: output, else: 0)))
    |> Map.update!("complete", &(&1 and input_known and output_known))
  end

  @doc """
  How many leases have ever been taken against `backend_id` on this node,
  since this server started. Monotonic, so the difference between two reads
  is exactly the checkouts in between — the arrivals `WaitEstimate` adds to
  a summary taken before them.
  """
  @spec opened(backend_id :: String.t()) :: non_neg_integer()
  def opened(backend_id) when is_binary(backend_id) do
    :ets.lookup_element(@counts, backend_id, 4, 0)
  rescue
    ArgumentError -> 0
  end

  @doc """
  Whether the accounting tables exist at all.

  Callers that gate behavior on saturation must consult this: a `depth/1` of 0
  from a dead table looks exactly like an idle backend, and routing everything
  at a saturated node because its counter is missing is worse than not
  routing on saturation at all.
  """
  @spec unavailable?() :: boolean()
  def unavailable?, do: :ets.whereis(@counts) == :undefined

  @doc """
  How long each in-flight request against `backend_id` has been running, in
  milliseconds. One entry per outstanding lease, oldest first.

  O(this backend's leases) — a range read on the per-backend index, never a
  scan of the node — and so **not** for the request path at depth: the fleet
  page and this server's summary tick read it. The request path's exact wait
  reads `elapsed_ms/2`, which is capped.
  """
  @spec elapsed_ms(backend_id :: String.t()) :: [non_neg_integer()]
  def elapsed_ms(backend_id) when is_binary(backend_id) do
    now = System.monotonic_time(:millisecond)
    for started <- :ets.select(@by_backend, started_spec(backend_id)), do: max(now - started, 0)
  rescue
    ArgumentError -> []
  end

  @doc """
  As `elapsed_ms/1`, but reads at most `at_most + 1` leases: `{:ok, ages}`
  when the backend holds no more than `at_most`, and `:more` when it holds
  more — so the caller's cost is bounded by its own cap, not by the backend's
  depth.
  """
  @spec elapsed_ms(backend_id :: String.t(), at_most :: pos_integer()) ::
          {:ok, [non_neg_integer()]} | :more
  def elapsed_ms(backend_id, at_most)
      when is_binary(backend_id) and is_integer(at_most) and at_most > 0 do
    now = System.monotonic_time(:millisecond)

    case bounded(:ets.select(@by_backend, started_spec(backend_id), at_most + 1), [], at_most) do
      {:ok, started} -> {:ok, Enum.map(started, &max(now - &1, 0))}
      :more -> :more
    end
  rescue
    ArgumentError -> {:ok, []}
  end

  # An ordered_set hands back a full chunk when there are enough matches, so
  # this is one select in practice; following the continuation keeps the cap
  # honest without relying on chunking the documentation does not promise.
  defp bounded(:"$end_of_table", acc, _room), do: {:ok, acc}

  defp bounded({started, continuation}, acc, room) do
    case room - length(started) do
      left when left < 0 -> :more
      left -> bounded(:ets.select(continuation), started ++ acc, left)
    end
  end

  # The key pattern binds the backend, so an ordered_set select traverses only
  # that backend's range rather than the table.
  defp started_spec(backend_id), do: [{{{backend_id, :"$1", :_}}, [], [:"$1"]}]

  defp unavailable do
    :telemetry.execute([:ixway, :gateway, :inflight_unavailable], %{count: 1}, %{})
    nil
  end

  @doc """
  The hysteresis table. Saturation stores `{backend_id, dwell_until_ms}`,
  and `{{backend_id, model}, dwell_until_ms}` for a per-model cap;
  EnginePressure uses a separate `{:engine_pressure, backend_id}` key with
  fenced trigger state. Owned here so both latches reset with the counters.
  """
  @spec diverting_table() :: atom()
  def diverting_table, do: @diverting

  @doc false
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@counts)
    :ets.delete_all_objects(@model_counts)
    :ets.delete_all_objects(@leases)
    :ets.delete_all_objects(@by_backend)
    :ets.delete_all_objects(@by_pid)
    :ets.delete_all_objects(@diverting)
    # Summaries describe leases that no longer exist; `opened` restarting
    # from zero would otherwise read as no arrivals against them.
    WaitEstimate.forget_summaries()
  rescue
    ArgumentError -> :ok
  end

  ## Server

  @impl true
  def init(_opts) do
    # Read per candidate per request, written per checkout/checkin — both
    # concurrency flags. The counter table is update_counter-only on the write
    # side, so its internal bookkeeping can be decentralized too.
    :ets.new(@counts, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true,
      decentralized_counters: true
    ])

    :ets.new(@model_counts, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true,
      decentralized_counters: true
    ])

    :ets.new(@leases, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    # An ordered_set with write_concurrency is a contention-adapting tree:
    # concurrent checkouts and checkins against one backend do not serialize
    # on a single bucket lock, and each touches only its own key.
    :ets.new(@by_backend, [
      :named_table,
      :ordered_set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    # Written per checkout/checkin, read only by this server on a :DOWN — not
    # worth the reader optimization.
    :ets.new(@by_pid, [:named_table, :duplicate_bag, :public, write_concurrency: true])

    :ets.new(@diverting, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    # Same owner, so the rolling duration history dies and restarts with the
    # counters it is interpreted against — a mean describing a fleet state
    # that no longer exists would be worse than no mean.
    WaitEstimate.ensure_table()
    LatencyPredictor.ensure_table()
    Utilization.ensure_table()
    Capability.ensure_table()
    {:ok, %{monitored: %{}, summary_timer: nil}}
  end

  @impl true
  def handle_cast({:watch, pid}, state) do
    # One monitor per process, not per lease: a process serving several
    # requests is monitored once and all of its leases are released together.
    if Map.has_key?(state.monitored, pid) do
      {:noreply, state}
    else
      ref = Process.monitor(pid)
      {:noreply, %{state | monitored: Map.put(state.monitored, pid, ref)}}
    end
  end

  # A checkout just took `backend_id` past the exact bound. Summarized now
  # rather than at the next tick, so the window in which that backend has no
  # summary — and its estimate reads `:unknown` — is one cast long.
  def handle_cast({:summarize, backend_id}, state) do
    WaitEstimate.summarize(backend_id)
    {:noreply, arm_summaries(state)}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    # A keyed lookup on the per-pid index, not a scan of every lease on the
    # node: a mass disconnect (deploy, LB flip) delivers a burst of :DOWNs,
    # and each one must cost only what that process was actually holding.
    for {^pid, lease} <- :ets.lookup(@by_pid, pid), do: checkin(lease)
    {:noreply, %{state | monitored: Map.delete(state.monitored, pid)}}
  end

  def handle_info(:summarize, state) do
    state = %{state | summary_timer: nil}

    case deep_backends() do
      [] ->
        {:noreply, state}

      deep ->
        Enum.each(deep, &WaitEstimate.summarize/1)
        {:noreply, arm_summaries(state)}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp deep_backends do
    :ets.select(@counts, [
      {{:"$1", :"$2", :_, :_}, [{:>, :"$2", WaitEstimate.exact_depth()}], [:"$1"]}
    ])
  end

  defp arm_summaries(%{summary_timer: nil} = state),
    do: %{state | summary_timer: Process.send_after(self(), :summarize, @summary_ms)}

  defp arm_summaries(state), do: state

  defp announce(nil), do: :ok

  defp announce({event, entry}) do
    Phoenix.PubSub.local_broadcast(Ixway.PubSub, topic(), {event, entry})
    :ok
  rescue
    # PubSub gone but the tables alive is a shutdown-ordering window. The
    # announcement is a page's convenience; the relay holding this lease is
    # the product, and it must not fail because a dashboard could not be told.
    ArgumentError -> :ok
  end
end
