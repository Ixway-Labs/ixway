defmodule IxwayWeb.NewsResolver do
  @moduledoc "Current signed-in product-news audiences; never derived from browser parameters."
  @behaviour Tayori.Resolver

  # Keep the reader’s dismissals and exact unread count in sync across tabs.
  @doc "Mounts the reader's news inbox and refreshes its visible count."
  @spec on_mount(
          stage :: :default,
          params :: map() | :not_mounted_at_router,
          session :: map(),
          socket :: Phoenix.LiveView.Socket.t()
        ) :: {:cont, Phoenix.LiveView.Socket.t()}
  def on_mount(:default, params, session, socket) do
    socket =
      socket
      |> Phoenix.LiveView.attach_hook(:notification_count, :handle_info, &count_event/2)
      |> Phoenix.LiveView.attach_hook(:inbox, :handle_event, &inbox_event/3)

    {:cont, socket} = Tayori.Live.on_mount(__MODULE__, params, session, socket)
    {:cont, exact_count(socket)}
  end

  defp inbox_event("dismiss_notification", %{"id" => id}, socket) do
    if reader = resolve_reader(socket), do: Ixway.News.dismiss(reader, id)
    {:halt, refresh_inbox(socket)}
  end

  defp inbox_event(
         "tayori:open",
         _,
         %{assigns: %{tayori: %{reader: %Tayori.Reader{} = reader} = state}} = socket
       ) do
    since = Tayori.new_after(reader)
    Tayori.mark_seen(reader)

    state = %{
      state
      | open: true,
        seen_before: since,
        categories: Tayori.Categories.by_key(),
        unread: 0,
        entry: nil
    }

    {:halt, put_panel(socket, state, state.limit)}
  end

  defp inbox_event("tayori:more", _, %{assigns: %{tayori: %{open: true} = state}} = socket),
    do: {:halt, put_panel(socket, state, length(state.entries) + state.limit)}

  defp inbox_event(
         "tayori:filter",
         %{"category" => category},
         %{assigns: %{tayori: %{open: true} = state}} = socket
       ),
       do: {:halt, put_panel(socket, %{state | category: category, entry: nil}, state.limit)}

  defp inbox_event(_, _, socket), do: {:cont, socket}

  defp put_panel(socket, state, limit) do
    entries = Ixway.News.inbox(state.reader, limit + 1, state.category)
    panel = %{state | entries: Enum.take(entries, limit), more: length(entries) > limit}
    Phoenix.Component.assign(socket, :tayori, Tayori.Panel.reactions(panel))
  end

  defp count_event({Tayori, event, _id}, socket)
       when event in [:published, :changed, :dismissed] do
    send(self(), :check_notification_count)
    {:cont, socket}
  end

  defp count_event(:check_notification_count, socket), do: {:halt, refresh_inbox(socket)}
  defp count_event(_message, socket), do: {:cont, socket}

  defp refresh_inbox(%{assigns: %{tayori: %{reader: %Tayori.Reader{} = reader} = state}} = socket) do
    socket =
      if state.open do
        socket = put_panel(socket, state, max(length(state.entries), state.limit))
        panel = socket.assigns.tayori
        entry = panel.entry && Enum.find(panel.entries, &(&1.id == panel.entry.id))
        Phoenix.Component.assign(socket, :tayori, %{panel | entry: entry})
      else
        socket
      end

    socket |> exact_count() |> refresh_archive(reader)
  end

  defp refresh_inbox(socket), do: socket

  defp exact_count(
         %{assigns: %{tayori: %{unread: n, reader: %Tayori.Reader{} = reader} = state}} = socket
       )
       when n > 0 do
    Phoenix.Component.assign(socket, :tayori, %{state | unread: Ixway.News.unread(reader)})
  end

  defp exact_count(socket), do: socket

  @impl true
  def resolve_user(%{assigns: assigns}), do: assigns[:current_scope]

  @impl true
  def resolve_access(scope),
    do: if(Ixway.Access.allowed?(scope, :operate_instance), do: :all, else: :forbidden)

  @impl true
  def resolve_reader(%{assigns: %{current_scope: scope}}) do
    case Ixway.Access.current(scope) do
      %{user: user} = current ->
        edition = if Ixway.ManagedPolicy.managed?(), do: "cloud", else: "oss"

        %Tayori.Reader{
          id: "user:#{user.id}",
          locale: "en",
          segments: [
            "user:#{user.id}",
            "edition:#{edition}" | Ixway.Extensions.news_segments(current)
          ],
          since: joined_at(user.inserted_at)
        }

      _ ->
        nil
    end
  end

  def resolve_reader(_), do: nil

  @doc "Drops cached panel content when the current reader's audience changes."
  @spec refresh(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh(%{assigns: %{tayori: %Tayori.Live.State{} = state}} = socket) do
    reader = resolve_reader(socket)

    if reader == state.reader do
      refresh_publishing_permission(socket, reader)
    else
      # Reader identity is bound to the signed-in session. Audiences can be
      # withdrawn while that session remains active; never retain its entry.
      socket
      |> Phoenix.Component.assign(
        :tayori,
        Tayori.Panel.new(reader, page: state.page, limit: state.limit)
      )
      |> exact_count()
      |> refresh_archive(reader)
    end
  end

  def refresh(socket), do: socket

  # The notification audience can stay the same after a publisher loses authority.
  defp refresh_publishing_permission(
         %{view: IxwayWeb.NewsLive, assigns: %{can_publish: had?}} = socket,
         reader
       ) do
    if had? == Ixway.News.publishable?(socket.assigns.current_scope),
      do: socket,
      else: refresh_archive(socket, reader)
  end

  defp refresh_publishing_permission(socket, _reader), do: socket

  defp refresh_archive(%{view: IxwayWeb.NewsLive} = socket, reader) do
    IxwayWeb.NewsLive.refresh_archive(socket, reader)
  end

  defp refresh_archive(socket, _reader), do: socket

  defp joined_at(%DateTime{} = at), do: at
  defp joined_at(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
  defp joined_at(_), do: nil
end
