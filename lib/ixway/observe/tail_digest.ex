defmodule Ixway.Observe.TailDigest do
  @moduledoc """
  The raw request firehose, coalesced for dashboard viewers.

  ## Why this process exists

  Three events cross PubSub per proxied request — an in-flight open, a settled
  tail row, and an in-flight close — and the pages that used to subscribe to
  them directly did per-event work per viewer: a `stream_insert` and a
  websocket diff a thousand times a second at a thousand requests a second,
  per viewer. Nobody can read a table that redraws a
  thousand times a second, and past ~2,000 rps the LiveView mailbox on a
  *proxying* node grows without bound, which turns a dashboard tab into a
  memory leak on the request plane.

  So this server subscribes to `Ixway.Observe.tail_topic/0` and
  `Ixway.Gateway.InFlight.topic/0` once per node, buffers what arrives, and
  publishes **one digest message at most every #{250}ms** on `topic/0` —
  the same coalescing contract `Ixway.Observe.Overview` already gives the
  figures pages, extended to the row-level pages (tail, requests, sessions).
  A viewer applies a whole interval's traffic in one pass and one render, so
  its cost scales with wall-clock time, not with request rate.

  ## Published to this node's viewers only

  The two raw topics reach this server differently, and the digest is
  published with `Phoenix.PubSub.local_broadcast/3` because of it:

    * **Settled rows cross the cluster.** The writer broadcasts them to every
      node, so every node's digest already holds every settled row in the
      cluster. Publishing digests cluster-wide as well handed each viewer one
      copy of every row *per node* — N identical digests' worth of work per
      interval, which is also why `Ixway.Fleet.Traffic` counts from the raw
      settlement topic rather than from here (ADR-0101).
    * **Opens and closes do not.** `InFlight` announces them node-locally, so
      `started` and `closed` carry only the requests this node is proxying. A
      page therefore shows another node's request once it settles, not while
      it is pending — the same thing it has always shown for requests that
      were already running when it mounted, since `InFlight.list/0` is
      node-local too.

  ## Idle costs nothing

  There is no periodic tick. The first buffered event after a flush arms a
  one-shot timer; the timer publishes and disarms. Zero traffic means zero
  timers, zero wakeups, and — via `hibernate_after` — a hibernated process
  holding no garbage.

  ## The buffer is bounded, and the shortfall is disclosed

  A digest is only smaller than the firehose if the interval's buffer cannot
  grow without bound. Above `max_events` per interval (config
  `:ixway, :tail_digest`, `max_events:`, default #{2_000}) arrivals are
  dropped and counted, and the count rides on the digest as `dropped:` so a
  page can say "N events elided" instead of silently showing a partial tail —
  the same honesty rule as UNPRICED-over-$0. At the default cap the
  digest only degrades above ~8,000 events/second, where a complete tail view
  is unreadable anyway.

  ## Why per-kind lists cannot misorder a row's lifecycle

  The digest carries three lists — `started`, `rows`, `closed`, each in
  arrival order — rather than one interleaved event list, and subscribers
  apply them in exactly that order. That is safe, and strictly safer than
  replaying the raw interleaving, because request ids are minted once at
  dispatch and never reused:

    * Applying every `started` before every settled row means a pending row
      can never overwrite its own settled row *within a digest*, whatever
      order the two arrived in — the settled insert always lands last.
    * A settled row removes its id from the page's pending set, and a close
      only deletes rows still pending, so applying `closed` last can never
      delete a settled row.
    * Two different requests never interact: every operation is keyed by
      request id.

  Across digest boundaries events are delivered in arrival order, which is
  the same exposure the raw firehose had.
  """

  use GenServer

  alias Ixway.Gateway.InFlight
  alias Ixway.Operator.{Settings, SettingsCache}

  # Matches the Writer's setting: an idle digest holds nothing
  # worth keeping resident, and traffic re-warms it on the first event.
  @hibernate_after 15_000

  @typedoc "One buffered firehose event, tagged with which raw topic it came from."
  @type tagged_event ::
          {:row, map()}
          | {:started, InFlight.entry()}
          | {:closed, InFlight.entry() | String.t()}

  @typedoc """
  What subscribers receive, wrapped as `{:tail_digest, digest}`.

  The element shapes are exactly the raw per-event payloads: `rows` holds the
  Writer's tail broadcast maps, `started`/`closed` hold `InFlight` entries
  (`closed` may hold a bare request id from a not-yet-upgraded peer node,
  matching the raw announcement's compatibility contract).
  """
  @type digest :: %{
          rows: [map()],
          started: [InFlight.entry()],
          closed: [InFlight.entry() | String.t()],
          dropped: non_neg_integer()
        }

  @doc "The PubSub topic carrying coalesced `{:tail_digest, digest}` messages."
  @spec topic() :: String.t()
  def topic, do: "ixway:observe:tail_digest"

  @doc """
  Starts the digest server.

  Options (all optional; tests use them to run isolated instances):

    * `:name` — defaults to `#{inspect(__MODULE__)}`; pass `nil` for unnamed
    * `:flush_ms` / `:max_events` — override config and defaults
    * `:publish_to` — publish digests on a different topic
  """
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name, hibernate_after: @hibernate_after)
  end

  @doc """
  Publishes whatever is buffered right now, without waiting out the interval.

  For tests and graceful drains — a test that instead waited out the
  coalescing timer would be asserting on the clock. Synchronous on purpose:
  local PubSub dispatch runs in this server's process, so when `flush/1`
  returns, the digest is already in every local subscriber's mailbox.
  Publishes nothing when nothing is buffered.
  """
  @spec flush(server :: GenServer.server()) :: :ok
  def flush(server \\ __MODULE__), do: GenServer.call(server, :flush)

  @doc """
  Builds the digest payload from tagged events in arrival order.

  Public because tests for the subscribing LiveViews build their messages
  through it — the one shape definition keeps hand-built test digests from
  drifting away from what this server actually publishes.
  """
  @spec digest(events :: [tagged_event()], dropped :: non_neg_integer()) :: digest()
  def digest(events, dropped \\ 0) when is_list(events) do
    %{
      rows: for({:row, row} <- events, do: row),
      started: for({:started, entry} <- events, do: entry),
      closed: for({:closed, closed} <- events, do: closed),
      dropped: dropped
    }
  end

  ## Server

  @impl true
  def init(opts) do
    Phoenix.PubSub.subscribe(Ixway.PubSub, Ixway.Observe.tail_topic())
    Phoenix.PubSub.subscribe(Ixway.PubSub, InFlight.topic())
    Phoenix.PubSub.subscribe(Ixway.PubSub, SettingsCache.topic())

    {:ok,
     %{
       # Prepended per event, reversed at publish: O(1) per arrival.
       events: [],
       count: 0,
       dropped: 0,
       timer: nil,
       flush_ms: opts[:flush_ms] || Settings.value!("tail.flush_ms"),
       max_events: opts[:max_events] || Settings.value!("tail.max_events"),
       settings_owned: is_nil(opts[:flush_ms]) and is_nil(opts[:max_events]),
       topic: opts[:publish_to] || topic()
     }}
  end

  @impl true
  def handle_info({:gateway_request, row}, state), do: {:noreply, buffer({:row, row}, state)}

  def handle_info({:request_started, entry}, state),
    do: {:noreply, buffer({:started, entry}, state)}

  def handle_info({:request_closed, closed}, state),
    do: {:noreply, buffer({:closed, closed}, state)}

  def handle_info(:flush, state), do: {:noreply, publish(%{state | timer: nil})}

  def handle_info(
        {SettingsCache, _origin, {:changed, key}},
        %{settings_owned: true} = state
      )
      when key in ["tail.flush_ms", "tail.max_events"] do
    {:noreply,
     %{
       state
       | flush_ms: Settings.value!("tail.flush_ms"),
         max_events: Settings.value!("tail.max_events")
     }}
  end

  # Raw-topic messages this server does not fold (future event kinds on either
  # topic) must not crash the digest for every viewer on the node.
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call(:flush, _from, state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    {:reply, :ok, publish(%{state | timer: nil})}
  end

  # Over the cap the event is counted rather than kept: a digest that could
  # grow without bound under sustained overload would just move the
  # unbounded mailbox from the viewer into this server.
  defp buffer(_event, %{count: count, max_events: max} = state) when count >= max do
    %{state | dropped: state.dropped + 1}
  end

  defp buffer(event, state) do
    arm(%{state | events: [event | state.events], count: state.count + 1})
  end

  # The first event after a flush arms the one-shot timer; everything else in
  # the interval rides along. No timer runs while the buffer is empty.
  defp arm(%{timer: nil} = state) do
    %{state | timer: Process.send_after(self(), :flush, state.flush_ms)}
  end

  defp arm(state), do: state

  defp publish(%{count: 0, dropped: 0} = state), do: state

  defp publish(state) do
    # Node-local: see "Published to this node's viewers only".
    Phoenix.PubSub.local_broadcast(
      Ixway.PubSub,
      state.topic,
      {:tail_digest, digest(Enum.reverse(state.events), state.dropped)}
    )

    %{state | events: [], count: 0, dropped: 0}
  end
end
