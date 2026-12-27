defmodule IxwayWeb.RequestLive.LiveMode do
  @moduledoc """
  The live request stream at `/requests?mode=live`.

  Live mode reads no ledger. It shows only what has arrived since the page
  opened plus what is in flight now, drawn from `Ixway.Observe.TailDigest` the
  way History's arrivals are, and it keeps the tail's honesty rules:

    * **Elided.** When traffic outruns the digest's buffer the shortfall arrives
      as a count and renders as an "N elided" badge, never as a complete-looking
      partial list.
    * **Pause.** Pausing freezes the table. Nothing is buffered: what the feed
      carries meanwhile is counted and shown as "N missed while paused", and
      resuming drops in-flight rows that finished in the gap, since their close
      was never seen.
    * **Order.** A digest applies `started`, then settled `rows`, then `closed`,
      the order under which batching cannot misorder a request's lifecycle. A
      close arriving after its settled row is ignored, or it would delete the
      real one.
    * **Counts.** The tally is requests seen, not events received; a request
      counted when it appeared is not counted again when it settles. A lease
      closes before the writer announces the row, and a digest can end between
      the two, so a closed request's id is kept until its row arrives.
      Fallback attempts, which open a lease each, are one request too.

  The functions here take and return the LiveView's socket, so the page keeps
  one `:requests` stream and one `handle_info/2` for both modes.

  ## Personal

  `IxwayWeb.Me.RequestsLive` runs the same mode on `/me/requests`. Its socket
  carries a `:custody` filter (`{:key_id, :in, key_ids}`), and an in-flight
  entry, a started announcement or a settled row is kept only when
  `Ixway.Query.Filter.matches?/2` says it satisfies that filter, so one rule
  decides all three. An entry that names no key does not match, and an empty key
  list matches nothing. The rest of the digest is counted but not shown: the
  "elided" figure stays a count of events, and "missed while paused" counts the
  viewer's own.
  """
  use IxwayWeb, :html

  import IxwayWeb.OnboardingComponents, only: [get_started: 1, setup_complete?: 0]

  import IxwayWeb.RequestComponents, only: [pending_row: 1, request_rows: 1]

  import Phoenix.LiveView,
    only: [connected?: 1, stream: 4, stream_insert: 4, stream_delete_by_dom_id: 3]

  alias Ixway.Gateway.InFlight
  alias Ixway.Query.Filter
  alias IxwayWeb.AccessPolicy

  @limit 200

  # Closed ids still waiting for their settled row are held in two generations
  # of at most this many. A relay that died never settles, so without a bound a
  # page left open would keep its id forever.
  @unsettled_limit 2_000

  @doc "The rows the table keeps."
  @spec limit() :: pos_integer()
  def limit, do: @limit

  @doc """
  Enters Live mode: the in-flight set is read now, so a page opened during a
  long request shows it, and the tallies start from what is on screen.
  """
  @spec enter(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def enter(socket) do
    open =
      if connected?(socket),
        do: Enum.filter(InFlight.list(), &visible?(socket, &1)),
        else: []

    socket
    |> Phoenix.Component.assign(
      setup_complete?: setup_complete?(socket),
      connect_open?:
        AccessPolicy.discoverable?(IxwayWeb.HarnessLive, socket.assigns.current_scope),
      count: length(open),
      elided: 0,
      missed: 0,
      paused: false,
      pending: MapSet.new(open, & &1.request_id),
      unsettled: {MapSet.new(), MapSet.new()},
      empty?: open == []
    )
    |> stream(:requests, Enum.map(open, &pending_row/1), reset: true)
  end

  @doc "Applies one digest in one pass, or counts it as missed while paused."
  @spec apply_digest(socket :: Phoenix.LiveView.Socket.t(), digest :: map()) ::
          Phoenix.LiveView.Socket.t()
  def apply_digest(%{assigns: %{paused: true}} = socket, digest) do
    seen =
      length(Enum.filter(digest.started, &visible?(socket, &1))) +
        length(Enum.filter(digest.rows, &visible?(socket, &1))) + digest.dropped

    Phoenix.Component.update(socket, :missed, &(&1 + seen))
  end

  def apply_digest(socket, digest) do
    socket
    |> apply_started(Enum.filter(digest.started, &visible?(socket, &1)))
    |> apply_rows(Enum.filter(digest.rows, &visible?(socket, &1)))
    |> apply_closed(digest.closed)
    |> Phoenix.Component.update(:elided, &(&1 + digest.dropped))
  end

  # The onboarding steps ask whether the deployment has taken a request, which
  # is not the viewer's to read.
  defp setup_complete?(%{assigns: %{custody: %Filter{}}}), do: true
  defp setup_complete?(_socket), do: setup_complete?()

  defp visible?(%{assigns: %{custody: %Filter{} = custody}}, item),
    do: Filter.matches?(custody, item)

  defp visible?(%{assigns: %{viewing: :org}}, _item), do: true

  @doc "Freezes the table."
  @spec pause(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def pause(socket), do: Phoenix.Component.assign(socket, :paused, true)

  @doc "Resumes, and drops pending rows whose close was missed while paused."
  @spec resume(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def resume(socket) do
    open = MapSet.new(InFlight.list(), & &1.request_id)
    stale = MapSet.difference(socket.assigns.pending, open)

    stale
    |> Enum.reduce(socket, &drop_pending(&2, &1))
    |> Phoenix.Component.assign(:paused, false)
  end

  defp apply_started(socket, entries) do
    Enum.reduce(entries, socket, fn entry, socket ->
      socket
      |> count_once(entry.request_id)
      |> stream_insert(:requests, pending_row(entry), at: 0, limit: @limit)
      |> Phoenix.Component.assign(:empty?, false)
      |> Phoenix.Component.update(:pending, &MapSet.put(&1, entry.request_id))
    end)
  end

  defp count_once(socket, id) do
    {recent, older} = socket.assigns.unsettled

    if Enum.any?([socket.assigns.pending, recent, older], &MapSet.member?(&1, id)),
      do: socket,
      else: Phoenix.Component.update(socket, :count, &(&1 + 1))
  end

  # A tail row states Input as `total_input_tokens` and keeps the provider's
  # raw meter in `input_tokens`; the shared request rows read Input from
  # `input_tokens`, as `RequestComponents.record_row/1` builds it. A tail row
  # that does not carry the total shows Input as unreported rather than the
  # raw meter standing in for it.
  defp shared_row(row) do
    row
    |> Map.put(:input_tokens, Map.get(row, :total_input_tokens))
    |> Map.put_new(:interrupted, false)
    |> Map.put_new(:unpriced, false)
  end

  defp apply_rows(socket, rows) do
    Enum.reduce(rows, socket, fn row, socket ->
      socket
      |> count_once(row.id)
      |> stream_insert(:requests, shared_row(row), at: 0, limit: @limit)
      |> Phoenix.Component.assign(:empty?, false)
      |> Phoenix.Component.update(:pending, &MapSet.delete(&1, row.id))
      |> Phoenix.Component.update(:unsettled, fn {recent, older} ->
        {MapSet.delete(recent, row.id), MapSet.delete(older, row.id)}
      end)
    end)
  end

  # Applied last, so a close can never delete a settled row: the settled insert
  # already removed the id from the pending set. The bare-binary clause keeps a
  # not-yet-upgraded peer node's broadcasts working during a rolling deploy.
  defp apply_closed(socket, closed) do
    Enum.reduce(closed, socket, fn close, socket ->
      request_id = closed_request_id(close)

      if MapSet.member?(socket.assigns.pending, request_id),
        do: drop_pending(socket, request_id),
        else: socket
    end)
  end

  defp drop_pending(socket, id) do
    socket
    |> stream_delete_by_dom_id(:requests, "requests-#{id}")
    |> Phoenix.Component.update(:pending, &MapSet.delete(&1, id))
    |> Phoenix.Component.update(:unsettled, &await_row(&1, id))
  end

  defp await_row({recent, older}, id) do
    recent = MapSet.put(recent, id)
    if MapSet.size(recent) >= @unsettled_limit, do: {MapSet.new(), recent}, else: {recent, older}
  end

  defp closed_request_id(%{request_id: request_id}), do: request_id
  defp closed_request_id(request_id) when is_binary(request_id), do: request_id

  attr :requests, :any, required: true, doc: "the LiveView stream"
  attr :count, :integer, required: true
  attr :setup_complete?, :boolean, required: true

  attr :connect_open?, :boolean,
    required: true,
    doc: "whether Connect a harness admits the reader"

  attr :limit, :integer, default: @limit
  attr :scope, :atom, default: :org, values: [:org, :mine]

  @doc "The live table and its empty state."
  @spec live_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def live_table(assigns) do
    ~H"""
    <.panel>
      <div :if={@count == 0} id="live-empty">
        <p :if={@setup_complete? and @scope == :org} class="px-4 py-6 text-sm text-base-content/70">
          New requests appear here as they arrive.
        </p>
        <p :if={@scope == :mine} class="px-4 py-6 text-sm text-base-content/70">
          New requests on your keys appear here as they arrive.
          <.link navigate={~p"/me/keys"} class="link">Your keys</.link>
        </p>
        <.empty_state
          :if={!@setup_complete? and @scope == :org}
          reason={:none_yet}
          title="No requests yet"
        >
          Requests stream in as they finish; earlier ones are under <.link
            patch={~p"/requests"}
            class="link"
          >History</.link>.
        </.empty_state>
        <.get_started
          :if={!@setup_complete? and @scope == :org}
          id="live-get-started"
          heading_tag="h2"
          title="Not connected yet? Three steps to a first request"
          class="px-4 pb-6"
          connect_open?={@connect_open?}
        />
      </div>

      <div id="live-table-wrapper" class={[@count == 0 && "hidden"]}>
        <%!--
          The shared request rows, so the live table cannot drift from the
          History table. The empty state above is this mode's own (it knows
          about onboarding), so the shared one is switched off.
        --%>
        <.request_rows prefix="live" rows={@requests} stream empty={false} scope={@scope} />
      </div>
    </.panel>
    """
  end
end
