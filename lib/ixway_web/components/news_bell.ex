defmodule IxwayWeb.NewsBell do
  @moduledoc """
  The signed-in reader's product news, setup checklist, outstanding MCP reviews
  and new findings in their own work.

  The findings item is a count computed for this reader on every update, not a
  News entry: `Ixway.Efficiency.Scope` decides it each time, so it goes when the
  access, the finding or detection does. It never counts anybody else's work.
  """
  use IxwayWeb, :live_component

  alias Ixway.Access, as: Authority
  alias Ixway.Admin.Plans
  alias Ixway.MyUsage
  alias IxwayWeb.{Charts, DashboardSidebar}
  alias IxwayWeb.Configure.SetupArea

  @doc "Ixway's name for the product news and review panel."
  @spec messages(state :: Tayori.Live.State.t() | nil) :: Tayori.Live.State.t() | nil
  def messages(nil), do: nil

  def messages(state),
    do: %{
      state
      | messages:
          Map.merge(state.messages, %{
            "title" => "Notifications",
            "button" => "Notifications",
            "empty" => "You're all caught up!",
            "allNews" => "All notifications"
          })
    }

  # Subscribe before the component's initial read so an arriving proposal
  # cannot fall between that read and subscribing. Only invalidations travel.
  @doc "Subscribes a connected news panel to pending review changes."
  @spec on_mount(
          stage :: :default,
          params :: map() | :not_mounted_at_router,
          session :: map(),
          socket :: Phoenix.LiveView.Socket.t()
        ) :: {:cont, Phoenix.LiveView.Socket.t()}
  def on_mount(:default, _params, _session, socket) do
    if connected?(socket) and socket.assigns[:tayori] do
      Plans.subscribe_reviews(socket.assigns.current_scope)

      {:cont,
       attach_hook(socket, :mcp_reviews, :handle_info, fn
         :mcp_reviews_changed, socket ->
           send_update(__MODULE__, id: "notifications-bell", refresh: true)
           {:halt, socket}

         _, socket ->
           {:cont, socket}
       end)}
    else
      {:cont, socket}
    end
  end

  @impl true
  def update(%{refresh: true}, socket),
    do: {:ok, socket |> load_reviews() |> load_findings()}

  def update(%{refresh_setup: ref}, %{assigns: %{setup_ref: ref}} = socket),
    do: {:ok, load_setup(socket)}

  def update(%{refresh_setup: _}, socket), do: {:ok, socket}

  def update(assigns, socket) do
    previous_scope = socket.assigns[:scope]
    changed? = previous_scope != assigns.scope
    opened? = assigns.tayori.open and !get_in(socket.assigns, [:tayori, Access.key(:open)])
    visible? = setup_visible?(assigns)
    visible_before? = socket.assigns[:setup_visible?]

    socket =
      socket
      |> assign(assigns)
      |> assign(:setup_visible?, visible?)

    socket = if changed?, do: reset_setup(socket), else: socket
    refresh? = changed? or opened?
    socket = if refresh?, do: load_reviews(socket), else: socket
    socket = load_findings(socket)

    appeared? = visible? and !visible_before?
    # Include unfinished setup in the destination's first badge. A mounted
    # browser event would briefly show only the news and review counts.
    {:ok, if(refresh? or appeared?, do: load_setup(socket), else: socket)}
  end

  defp setup_visible?(assigns), do: assigns.tayori.open or assigns.archive or assigns.settings?

  @impl true
  def handle_event("dismiss_setup_completion", _params, socket),
    do: {:noreply, assign(socket, :setup_just_completed?, false)}

  defp reset_setup(socket) do
    if timer = socket.assigns[:setup_timer], do: Process.cancel_timer(timer)

    assign(socket,
      setup_progress: nil,
      setup_steps: [],
      setup_ref: nil,
      setup_timer: nil,
      setup_just_completed?: false
    )
  end

  defp schedule_setup(socket, delay) do
    if timer = socket.assigns[:setup_timer], do: Process.cancel_timer(timer)
    ref = make_ref()
    timer = send_update_after(__MODULE__, [id: socket.assigns.id, refresh_setup: ref], delay)
    assign(socket, setup_ref: ref, setup_timer: timer)
  end

  defp load_setup(socket) do
    {checklist?, progress} = setup_progress(socket.assigns)

    if connected?(socket) do
      send_update(DashboardSidebar,
        id: "dashboard-navigation",
        setup_complete?: progress != nil and progress.complete?
      )
    end

    visible_steps = if checklist? and progress != nil, do: progress.steps, else: []

    socket =
      assign(socket,
        setup_progress: progress,
        setup_steps: visible_steps,
        setup_just_completed?: completion_notice?(socket.assigns, visible_steps)
      )

    if progress && connected?(socket), do: schedule_setup(socket, 30_000), else: socket
  end

  defp setup_progress(assigns) do
    Authority.pass(fn ->
      scope = Authority.current(assigns.scope)
      checklist? = show_checklist?(scope)

      progress =
        if scope && (checklist? or assigns.settings?),
          do: SetupArea.progress(scope, assigns.setup_visible?)

      {checklist?, progress}
    end)
  end

  defp show_checklist?(%{role: role}) when role in ~w(owner operator), do: true
  defp show_checklist?(_scope), do: Ixway.Extensions.setup_flow() != nil

  defp completion_notice?(%{tayori: %{open: true}}, _steps), do: false
  defp completion_notice?(%{setup_steps: []}, _steps), do: false

  defp completion_notice?(previous, steps),
    do:
      complete?(steps) and (previous.setup_just_completed? or not complete?(previous.setup_steps))

  defp complete?([]), do: false
  defp complete?(steps), do: Enum.all?(steps, &(&1.state == :done))

  defp load_reviews(socket) do
    if timer = socket.assigns[:expiry_timer], do: Process.cancel_timer(timer)
    reviews = Plans.pending_reviews(socket.assigns.scope)

    timer =
      with [first | _] <- reviews,
           true <- connected?(socket) do
        delay = max(DateTime.diff(first.expires_at, DateTime.utc_now(), :millisecond) + 1, 1)
        send_update_after(__MODULE__, [id: socket.assigns.id, refresh: true], delay)
      else
        _ -> nil
      end

    assign(socket, reviews: reviews, expiry_timer: timer)
  end

  defp load_findings(socket) do
    count = Authority.pass(fn -> MyUsage.new_findings(socket.assigns.scope) end)
    assign(socket, :new_findings, count)
  end

  attr :entry, :map, required: true

  @spec dismiss(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def dismiss(assigns) do
    ~H"""
    <button
      type="button"
      class="btn btn-ghost btn-xs"
      phx-click="dismiss_notification"
      phx-value-id={@entry.id}
      aria-label={"Dismiss " <> @entry.translation.title}
    >Dismiss</button>
    """
  end

  @impl true
  def render(assigns) do
    reviews = length(assigns.reviews)
    unread = assigns.tayori.unread
    remaining = Enum.count(assigns.setup_steps, &(&1.state != :done))
    # One item however many findings: the badge counts things to look at.
    findings = min(assigns.new_findings, 1)

    label =
      [
        assigns.tayori.messages["button"],
        setup_label(remaining),
        if(unread > 0, do: Tayori.Messages.unread(assigns.tayori.messages, unread)),
        if(reviews > 0,
          do: "#{reviews} MCP #{if reviews == 1, do: "change", else: "changes"} to review"
        ),
        if(findings > 0, do: findings_label(assigns.new_findings))
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")

    assigns =
      assign(assigns,
        count: unread + reviews + remaining + findings,
        remaining: remaining,
        label: label
      )

    ~H"""
    <div id={@id}>
      <button
        id="product-news-open"
        data-header-tip={@tayori.messages["button"]}
        type="button"
        class={["tayori-button btn btn-ghost btn-sm", @count > 0 && "ix-notifications-pending"]}
        phx-click="tayori:open"
        aria-haspopup="dialog"
        aria-expanded={to_string(@tayori.open)}
        aria-controls="tayori-panel"
        aria-label={@label}
      >
        <.icon name={if @count > 0, do: "hero-bell-solid", else: "hero-bell"} class="size-5" />
        <span class="hidden xl:inline">{@tayori.messages["button"]}</span>
        <span :if={@count > 0} class="tayori-badge" aria-hidden="true">
          {@count}
        </span>
      </button>
      <ix-toast
        :if={@setup_just_completed? && !@tayori.open}
        id="first-request-complete"
        role="status"
        class="ix-toast-card fixed right-3 top-16 z-30 max-w-xs rounded-box border border-primary p-4"
      >
        <p class="font-semibold">{@setup_progress.next.title}</p>
        <p class="my-2 text-sm">
          {@setup_progress.next.detail}
        </p>
        <.link navigate={@setup_progress.next.path} class="btn btn-sm btn-primary">{@setup_progress.next.action}</.link>
        <button
          type="button"
          class="btn btn-sm btn-ghost"
          data-toast-dismiss
          phx-click="dismiss_setup_completion"
          phx-target={@myself}
        >Dismiss</button>
      </ix-toast>
      <.portal
        :if={@tayori.open && @tayori.entry}
        id="dismiss-notification-detail"
        target="#tayori-panel-entry"
      >
        <.dismiss entry={@tayori.entry} />
      </.portal>
      <.portal
        :for={entry <- @tayori.entries}
        :if={@tayori.open && !@tayori.entry}
        id={"dismiss-panel-#{entry.id}"}
        target={"#tayori-entry-#{entry.id}"}
      >
        <.dismiss entry={entry} />
      </.portal>
      <.portal
        :for={
          {id, target} <- [
            {"panel-setup", "#tayori-panel .tayori-panel-header"},
            {"archive-setup", "#news-archive-reviews"}
          ]
        }
        :if={
          @setup_steps != [] and
            ((id == "panel-setup" and @tayori.open and !@tayori.entry) or
               (id == "archive-setup" and @archive))
        }
        id={id}
        target={target}
      >
        <section
          class="ix-news-reviews ix-onboarding"
          data-setup-checklist
          aria-labelledby={"#{id}-title"}
        >
          <div class="flex items-center justify-between gap-2">
            <h3 id={"#{id}-title"} class="font-display font-bold">
              {if @remaining == 0, do: @setup_progress.next.title, else: @setup_progress.title}
            </h3>
          </div>
          <Charts.meter
            id={"#{id}-progress"}
            label="Setup"
            value={length(@setup_steps) - @remaining}
            limit={length(@setup_steps)}
            unit={:count}
            share
            of="done"
            size={:compact}
          />
          <SetupArea.first_request_path :if={@remaining > 0} steps={@setup_steps} prefix={id} />
          <div :if={@remaining == 0} class="space-y-2 text-sm">
            <p>
              {@setup_progress.next.detail}
            </p>
            <.link navigate={@setup_progress.next.path} class="btn btn-sm btn-primary">{@setup_progress.next.action}</.link>
          </div>
        </section>
      </.portal>
      <.portal
        :for={
          {id, target} <-
            [
              if(@tayori.open and is_nil(@tayori.entry),
                do: {"news-reviews", "#tayori-panel .tayori-panel-header"}
              ),
              if(@archive, do: {"archive-reviews", "#news-archive-reviews"})
            ]
            |> Enum.reject(&is_nil/1)
        }
        :if={@reviews != []}
        id={id}
        target={target}
      >
        <section class="ix-news-reviews" aria-labelledby={"#{id}-title"}>
          <h3 id={"#{id}-title"} class="text-sm font-semibold">MCP changes to review</h3>
          <ul role="list">
            <li :for={review <- @reviews}>
              <.link
                navigate={~p"/configure/mcp-changes/#{review.id}"}
                class="flex items-center justify-between gap-2 py-2 text-sm hover:underline"
              >
                <span class="truncate">{review.title}</span>
                <.icon name="hero-arrow-right-micro" class="size-4 shrink-0" />
              </.link>
            </li>
          </ul>
        </section>
      </.portal>
      <.portal
        :for={
          {id, target, shown?} <- [
            {"news-findings", "#tayori-panel .tayori-panel-header",
             @tayori.open and is_nil(@tayori.entry)},
            {"archive-findings", "#news-archive-reviews", @archive}
          ]
        }
        :if={shown? and @new_findings > 0}
        id={id}
        target={target}
      >
        <section class="ix-news-reviews" aria-labelledby={"#{id}-title"}>
          <h3 id={"#{id}-title"} class="text-sm font-semibold">Your findings</h3>
          <.link
            navigate={~p"/me/findings"}
            class="flex items-center justify-between gap-2 py-2 text-sm hover:underline"
          >
            <span>{findings_label(@new_findings)} in your work</span>
            <.icon name="hero-arrow-right-micro" class="size-4 shrink-0" />
          </.link>
        </section>
      </.portal>
    </div>
    """
  end

  defp findings_label(1), do: "1 new finding"
  defp findings_label(count), do: "#{delimit(count)} new findings"

  defp setup_label(0), do: nil
  defp setup_label(1), do: "1 setup step remaining"
  defp setup_label(count), do: "#{count} setup steps remaining"
end
