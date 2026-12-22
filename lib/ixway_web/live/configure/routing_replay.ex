defmodule IxwayWeb.Configure.RoutingReplay do
  @moduledoc """
  Gateway › Routing › Profiles › a profile › Draft replay (ADR-0249 decision 5).

  The board replays the profile's draft — the edit staged in the Profiles
  page's draft, or the saved profile when nothing is staged — over a window
  of the requests it served, through `Ixway.Observe.Routing.WhatWouldChange`.
  It opens from the profile editor at `?profile=<name>&replay=<window>`;
  the window is part of the address.

  The window is read once, in the background (`start_async`), so the page
  never waits on the read; an unbounded read over a large request table is
  slow, so every window reads at most 500 decisions within 30 days. The
  threshold slider and "Try one request" then answer from what was read, without
  reading Postgres again (a slider move re-scores 500 decisions in about
  5 ms). Off the request path throughout.
  """

  use IxwayWeb, :html

  import Phoenix.LiveView, only: [start_async: 3]

  alias Ixway.Observe.Routing.WhatWouldChange
  alias IxwayWeb.{Configure, Metric, TimeText}
  alias IxwayWeb.Configure.{Review, RoutingProfileChange}
  alias IxwayWeb.RoutingStrategies

  @events ~w(replay_threshold replay_try)
  @windows %{"100" => 100, "500" => 500, "since" => :since_change}

  @doc "The board's events. Both only read: they replay what was already read."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc "Where the board for profile `name` opens, at `window`."
  @spec board_path(name :: String.t(), window :: String.t()) :: String.t()
  def board_path(name, window \\ "500"),
    do: Configure.tab_path("routing", "profiles", profile: name, replay: window)

  @doc """
  Opens the board when the address asks for it (`replay=`), and starts the
  window's read. Any other Profiles address closes it.
  """
  @spec open(socket :: Phoenix.LiveView.Socket.t(), params :: map()) ::
          Phoenix.LiveView.Socket.t()
  def open(socket, %{"replay" => window, "profile" => name})
      when is_binary(name) and name not in ["", "new"] do
    window_key = if Map.has_key?(@windows, window), do: window, else: "500"
    {document, staged?} = document(socket.assigns, name)
    base = %{name: name, window: window_key, staged?: staged?, tried: nil}

    cond do
      is_nil(document) ->
        assign(
          socket,
          :replay,
          Map.put(base, :status, {:error, "No routing profile named #{name}."})
        )

      not WhatWouldChange.replayable?(RoutingProfileChange.strategy_module(document)) ->
        socket
        |> assign(:replay, Map.merge(base, %{status: :not_replayable, document: document}))
        |> assign(:replay_prepared, nil)

      true ->
        ref = make_ref()
        window = Map.fetch!(@windows, window_key)

        socket
        |> assign(:replay, Map.merge(base, %{status: :loading, ref: ref, document: document}))
        |> assign(:replay_prepared, nil)
        |> start_async(:routing_replay, fn ->
          {ref, WhatWouldChange.load(name, document, window)}
        end)
    end
  end

  def open(socket, _params), do: assign(socket, :replay, nil)

  # The draft the editor staged for this profile, else the saved profile.
  defp document(assigns, name) do
    case Map.get(Review.draft(assigns), RoutingProfileChange.key(name)) do
      %{payload: %{profile: profile}} -> {profile, true}
      _none -> {RoutingProfileChange.saved(name), false}
    end
  end

  @doc "Takes the window's read when it arrives; a read for an older address is dropped."
  @spec handle_async(result :: term(), socket :: Phoenix.LiveView.Socket.t()) ::
          Phoenix.LiveView.Socket.t()
  def handle_async({:ok, {ref, result}}, %{assigns: %{replay: %{ref: ref} = replay}} = socket) do
    case result do
      {:ok, prepared} ->
        socket
        |> assign(:replay_prepared, prepared)
        |> assign(:replay, ready(replay, prepared))

      {:error, message} ->
        assign(socket, :replay, %{replay | status: {:error, message}})
    end
  end

  def handle_async({:exit, _reason}, %{assigns: %{replay: %{} = replay}} = socket),
    do: assign(socket, :replay, Map.put(replay, :status, {:error, "The replay did not finish."}))

  def handle_async(_stale, socket), do: socket

  defp ready(replay, prepared) do
    Map.merge(replay, %{
      status: :ready,
      module: prepared.module,
      since: prepared.since,
      threshold: prepared.threshold,
      summary: WhatWouldChange.summary(prepared),
      requests: WhatWouldChange.requests(prepared)
    })
  end

  ## Events

  @doc "Answers one of `events/0`."
  @spec handle_event(event :: String.t(), params :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event(
        "replay_threshold",
        %{"threshold" => value},
        %{assigns: %{replay_prepared: %{} = prepared, replay: replay}} = socket
      ) do
    case Float.parse(to_string(value)) do
      {threshold, _rest} ->
        prepared = WhatWouldChange.rethreshold(prepared, threshold)

        tried =
          replay.tried && WhatWouldChange.explain(prepared, replay.tried.id)

        {:noreply,
         socket
         |> assign(:replay_prepared, prepared)
         |> assign(:replay, %{ready(replay, prepared) | tried: tried})}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event(
        "replay_try",
        %{"request" => id},
        %{assigns: %{replay_prepared: %{} = prepared, replay: replay}} = socket
      ) do
    {:noreply, assign(socket, :replay, %{replay | tried: WhatWouldChange.explain(prepared, id)})}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  ## The board

  attr :replay, :map, required: true

  @doc "The Draft replay board."
  @spec board(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def board(assigns) do
    ~H"""
    <section id="routing-replay" class="space-y-4">
      <div class="flex flex-wrap items-end justify-between gap-3">
        <div class="min-w-0">
          <.link
            id="routing-replay-back"
            patch={Configure.tab_path("routing", "profiles", profile: @replay.name)}
            class="link text-sm"
          >← {@replay.name}</.link>
          <h2 class="mt-1 text-lg font-semibold">Draft Replay</h2>
          <.subtitle replay={@replay} />
        </div>
        <nav id="routing-replay-window" aria-label="Window" class="join">
          <.link
            :for={{label, key} <- [{"100", "100"}, {"500", "500"}, {"Since last change", "since"}]}
            id={"routing-replay-window-#{key}"}
            patch={board_path(@replay.name, key)}
            aria-current={key == @replay.window && "true"}
            class={[
              "join-item btn btn-sm",
              if(key == @replay.window, do: "btn-neutral", else: "btn-ghost")
            ]}
          >{label}</.link>
        </nav>
      </div>

      <div id="routing-replay-caveat" class="ix-panel rounded-box space-y-1 p-3 text-sm">
        <p>{WhatWouldChange.caveat()}</p>
        <p :if={estimated(@replay) != []} id="routing-replay-estimated">
          Models the live profile never had cannot be replayed:
          <span :for={target <- estimated(@replay)} class="font-mono">
            {WhatWouldChange.label(target)}
          </span>
          {if length(estimated(@replay)) == 1, do: "is", else: "are"} new, so {if length(
                                                                                    estimated(@replay)
                                                                                  ) == 1,
                                                                                  do: "its",
                                                                                  else: "their"} share is an estimate from {if length(
                                                                                                                                 estimated(
                                                                                                                                   @replay
                                                                                                                                 )
                                                                                                                               ) ==
                                                                                                                                 1,
                                                                                                                               do:
                                                                                                                                 "its",
                                                                                                                               else:
                                                                                                                                 "their"} class.
        </p>
        <p :if={mode(@replay) == :shadow} id="routing-replay-shadow" class="text-muted">
          The draft is in Shadow: requests go to its first model. Set Enforced to see the
          strategy's choices.
        </p>
        <p class="text-xs text-muted">
          <.link
            href={Ixway.Docs.url("routing-profiles#what-would-change")}
            target="_blank"
            class="link"
          >
            Replay before enforcing
          </.link>
        </p>
      </div>

      <.status replay={@replay} />
    </section>
    """
  end

  attr :replay, :map, required: true

  defp status(%{replay: %{status: :loading}} = assigns) do
    ~H"""
    <p id="routing-replay-loading" class="text-sm text-muted">Replaying the window…</p>
    """
  end

  defp status(%{replay: %{status: {:error, message}}} = assigns) do
    assigns = assign(assigns, :message, message)

    ~H"""
    <p id="routing-replay-error" role="alert" class="text-sm text-error">{@message}</p>
    """
  end

  defp status(%{replay: %{status: :not_replayable}} = assigns) do
    assigns =
      assign(
        assigns,
        :label,
        RoutingStrategies.label(RoutingProfileChange.strategy_module(assigns.replay.document))
      )

    ~H"""
    <p id="routing-replay-not-replayable" class="ix-panel rounded-box p-4 text-sm">
      {@label} decisions cannot be replayed: the ranking came from a service, not the
      record.
    </p>
    """
  end

  defp status(%{replay: %{status: :ready, summary: %{decisions: 0}}} = assigns) do
    ~H"""
    <p id="routing-replay-empty" class="ix-panel rounded-box p-4 text-sm text-muted">
      This profile served no requests in the window, so there is nothing to replay.
    </p>
    """
  end

  defp status(%{replay: %{status: :ready}} = assigns) do
    assigns = assign(assigns, :summary, assigns.replay.summary)

    ~H"""
    <div id="routing-replay-stats" class="ix-stats">
      <%!-- drill: none — figures of a replay over an unsaved draft; no recorded rows stand behind them, and the switches table below is their breakdown --%>
      <.stat
        id="routing-replay-switched"
        label="Would switch"
        hint={switched_hint(@summary.switched, @summary.decisions)}
      >
        {@summary.switched}
      </.stat>
      <.stat id="routing-replay-cost" label="Cost change" hint={cost_hint(@summary.cost)}>
        {cost(@summary.cost)}
      </.stat>
      <.stat
        id="routing-replay-local"
        label="Moved to local"
        hint={"local share #{percent_of(@summary.local.live, @summary.local.of)} → #{percent_of(@summary.local.draft, @summary.local.of)}"}
      >
        {signed(@summary.local.moved)}
      </.stat>
      <.stat
        id="routing-replay-unreplayed"
        label="Could not replay"
        hint={unreplayed_hint(@summary.unreplayed)}
      >
        {@summary.decisions - @summary.replayed}
      </.stat>
    </div>

    <ul :if={@summary.unreplayed != []} id="routing-replay-reasons" class="space-y-1 text-sm">
      <li :for={{reason, n} <- @summary.unreplayed}>
        <span class="font-mono">{n}</span> {WhatWouldChange.unreplayed(reason)}
      </li>
    </ul>

    <.threshold
      :if={@replay.threshold && @summary.scores}
      threshold={@replay.threshold}
      scores={@summary.scores}
      module={@replay.module}
    />

    <div class="grid items-start gap-3 lg:grid-cols-[minmax(0,1.4fr)_minmax(0,1fr)]">
      <section
        id="routing-replay-switches"
        aria-label="Switches"
        class="ix-panel rounded-box min-w-0 overflow-x-auto"
      >
        <%!-- drill: none — counts from the draft's replay; "Single Request" explains a single request --%>
        <p :if={@summary.switches == []} class="px-4 py-3 text-muted">
          No request would go somewhere else.
        </p>
        <.live_component
          :if={@summary.switches != []}
          module={IxwayWeb.DataTable}
          id="routing-replay-switch-table"
          rows={@summary.switches}
          row_id={&:erlang.phash2({&1.live, &1.draft})}
          sort={{:requests, :desc}}
        >
          <:col
            :let={row}
            label="Live → draft"
            field={:switch}
            sort={&switch_label/1}
            class="font-mono text-xs"
          >
            {switch_label(row)}
            <span :if={row.estimated?} class="ix-tag">estimate</span>
          </:col>
          <:col :let={row} label="Requests" sort={:requests} class="font-mono">
            {row.requests}
          </:col>
          <:col :let={row} label="Cost change" sort={:delta_usd} class="font-mono">
            {if row.delta_usd, do: Metric.signed_money(row.delta_usd), else: "—"}
          </:col>
        </.live_component>
      </section>
      <.try_one requests={@replay.requests} tried={@replay.tried} />
    </div>
    """
  end

  attr :threshold, :map, required: true
  attr :scores, :map, required: true
  attr :module, :atom, required: true

  defp threshold(assigns) do
    assigns =
      assign(assigns,
        rows: bins(assigns.scores),
        label: RoutingStrategies.label(assigns.module)
      )

    ~H"""
    <section
      id="routing-replay-threshold"
      aria-label="Score distribution"
      class="ix-panel rounded-box space-y-3 p-4"
    >
      <div class="flex flex-wrap items-baseline justify-between gap-2">
        <h3 class="text-base font-semibold">{@label} Score Distribution</h3>
        <span class="font-mono text-xs text-muted">
          {@scores.count} recorded · draft {fmt(@threshold.draft)} · live {fmt(@threshold.live)}
        </span>
      </div>
      <IxwayWeb.Charts.histogram
        id="routing-replay-histogram"
        rows={@rows}
        bins={length(@rows)}
        unit={:none}
        label={"#{@label} recorded scores"}
      />
      <.form
        for={%{}}
        as={:replay}
        id="routing-replay-threshold-form"
        phx-change="replay_threshold"
      >
        <label for="replay-threshold" class="text-sm font-semibold">Threshold</label>
        <IxwayWeb.Controls.slider
          id="replay-threshold"
          name="threshold"
          value={@threshold.draft}
          min={@threshold.min}
          max={@threshold.max}
          step="0.01"
          disabled={@threshold.locked}
          phx-throttle="150"
        />
      </.form>
      <p :if={!@threshold.locked} class="text-xs text-muted">
        Moving the slider re-scores the recorded scores; the numbers above follow. The draft
        is unchanged.
      </p>
      <p :if={@threshold.locked} id="routing-replay-threshold-locked" class="text-xs text-muted">
        A gateway-wide override sets this threshold, so the replay runs at it.
        <.link
          href={Configure.tab_path("routing", "advanced") <> "#routing-policy-overrides"}
          class="link"
        >Routing › Advanced</.link>
      </p>
    </section>
    """
  end

  attr :requests, :list, required: true
  attr :tried, :map, default: nil

  defp try_one(assigns) do
    ~H"""
    <section
      id="routing-replay-try"
      aria-label="Single Request"
      class="ix-panel rounded-box space-y-3 p-4"
    >
      <h3 class="text-base font-semibold">Single Request</h3>
      <.form for={%{}} as={:try} id="routing-replay-try-form" phx-change="replay_try">
        <IxwayWeb.CoreComponents.native_picker
          id="replay-try-request"
          name="request"
          aria-label="Request"
          class="select select-sm w-full font-mono"
        >
          <option value="">Choose a recorded request</option>
          <option
            :for={request <- @requests}
            value={request.id}
            selected={@tried && @tried.id == request.id}
          >
            {request_label(request)}
          </option>
        </IxwayWeb.CoreComponents.native_picker>
      </.form>
      <div :if={@tried} id="routing-replay-tried" class="space-y-1 text-sm">
        <p>
          <span class="text-muted">Live sent it to</span>{" "}
          <span class="font-mono">{WhatWouldChange.label(@tried.live)}</span>
        </p>
        <p :if={@tried.draft}>
          <span class="text-muted">Draft would send it to</span>{" "}
          <span class={["font-mono", @tried.switched? && "text-primary-text"]}>
            {WhatWouldChange.label(@tried.draft)}
          </span>
        </p>
        <p class="text-muted">Why: {@tried.why}</p>
      </div>
    </section>
    """
  end

  ## Helpers

  attr :replay, :map, required: true

  defp subtitle(assigns) do
    ~H"""
    <p class="mt-1 text-sm text-muted">
      {[
        if(@replay.staged?,
          do: "Your unsaved draft, replayed over ",
          else: "No unsaved change: the saved profile, replayed over "
        ),
        window_words(@replay),
        "."
      ]}
    </p>
    """
  end

  # Iodata: the one instant in it is a localised `<time>`, not text.
  defp window_words(%{window: "since", status: :ready, since: %DateTime{} = since}),
    do: [
      "up to 500 requests from the last #{WhatWouldChange.lookback_days()} days after its last change (",
      TimeText.display(since, :minute),
      ")"
    ]

  defp window_words(%{window: "since", status: :ready}),
    do:
      "up to 500 requests from the last 7 days because recent topology history shows no change to this profile"

  defp window_words(%{window: "since"}), do: "the requested history window"

  defp window_words(%{window: window}),
    do:
      "the last #{window} requests this profile served in the last " <>
        "#{WhatWouldChange.lookback_days()} days"

  defp estimated(%{status: :ready, summary: %{estimated: estimated}}), do: estimated
  defp estimated(_replay), do: []

  defp mode(%{status: :ready, summary: %{mode: mode}}), do: mode
  defp mode(_replay), do: nil

  defp switched_hint(_n, 0), do: "of 0"
  defp switched_hint(n, of), do: "#{percent_of(n, of)} of #{of}"

  defp signed(n) when n > 0, do: "+#{n}"
  defp signed(n), do: to_string(n)

  defp cost(%{priced: 0}), do: "—"
  defp cost(%{delta_usd: delta}), do: Metric.signed_money(delta)

  defp cost_hint(%{priced: 0, excluded: excluded}),
    do: "no request priced from the price table on both sides (#{excluded} not compared)"

  defp cost_hint(%{delta_pct: pct, priced: priced, excluded: excluded}) do
    pct = if pct, do: "#{signed_float(pct)}% · ", else: ""
    "#{pct}priced models only · #{priced} compared, #{excluded} not"
  end

  defp signed_float(value) when value > 0, do: "+#{Float.round(value, 1)}"
  defp signed_float(value), do: "#{Float.round(value, 1)}"

  defp switch_label(row),
    do: "#{WhatWouldChange.label(row.live)} → #{WhatWouldChange.label(row.draft)}"

  defp unreplayed_hint([]), do: "every request replayed"
  defp unreplayed_hint([{reason, _n} | _rest]), do: WhatWouldChange.unreplayed(reason)

  defp fmt(nil), do: "—"
  defp fmt(value), do: :erlang.float_to_binary(value * 1.0, decimals: 2)

  # The chart's rows: one per bin, `from`/`to` in the threshold's units.
  defp bins(%{bins: counts, min: min, max: max}) do
    width = (max - min) / length(counts)

    counts
    |> Enum.with_index(1)
    |> Enum.map(fn {count, bin} ->
      %{
        "bin" => bin,
        "from" => fmt(min + (bin - 1) * width),
        "to" => fmt(min + bin * width),
        "count" => count
      }
    end)
  end

  defp request_label(request) do
    "#{String.slice(request.id, 0, 8)} · #{TimeText.format(request.requested_at, :minute)} · " <>
      if(request.switched?,
        do: "switches",
        else: if(request.draft, do: "stays", else: "not replayed")
      )
  end
end
