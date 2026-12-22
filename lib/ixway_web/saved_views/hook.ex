defmodule IxwayWeb.SavedViews.Hook do
  @moduledoc """
  Which saved view a page is on, and the `saved_view:*` events of its
  heading control (ADR-0217). Joins the signed-in live session after
  `IxwayWeb.NavState`, and has its shape: `on_mount` attaches hooks, and no
  page handles these events itself.

  On every page it holds the reader's views for the header
  in a tracked socket assign. On a page that can be saved
  (`IxwayWeb.SavedViews.page_for/1`) it also assigns `@saved_views`, which
  the page passes to `page_heading`'s `views` attr, and:

    * on each `handle_params`, computes the URL's view params and compares
      them with the active view. A patch from the page's own filter events
      stays in this process, so "modified" is exact; a fresh mount finds the
      active view by equality against the reader's views of the page;
    * on the page's own `"clear"`, leaves the view: Clear means the page's
      defaults, not the view's;
    * handles `saved_view:*` events and halts them.

  What a write stores is computed here from the URL the page is showing,
  never taken from the event's params, and every write goes through
  `Ixway.SavedViews`, which admits only the view's author. The events are on
  `IxwayWeb.AccessPolicy`'s workflow allowlist, so the access hook ahead of
  this one has already re-checked the reader's authority and the page's
  admission for each one.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, put_flash: 3, push_patch: 2]

  alias Ixway.SavedViews, as: Store
  alias IxwayWeb.SavedViews

  @doc "Initializes the page's saved view state and installs the supported event handlers."
  @spec on_mount(
          stage :: :default,
          params :: map() | :not_mounted_at_router,
          session :: map(),
          socket :: Phoenix.LiveView.Socket.t()
        ) :: {:cont, Phoenix.LiveView.Socket.t()}
  def on_mount(:default, _params, _session, socket) do
    socket = assign(socket, :saved_views, nil)

    cond do
      socket.parent_pid ->
        {:cont, socket}

      page = SavedViews.page_for(socket.view) ->
        {socket, views} = load(socket)

        state = %{
          page: page,
          scope: socket.assigns.current_scope,
          views: Enum.filter(views, &(&1.page == Atom.to_string(page.id))),
          current: %{},
          ignored: [],
          active: nil,
          modified?: false,
          dialog: nil,
          error: nil
        }

        {:cont,
         socket
         |> assign(:saved_views, state)
         |> attach_hook(:saved_views_params, :handle_params, &params/3)
         |> attach_hook(:saved_views_events, :handle_event, &event/3)}

      true ->
        {socket, _views} = load(socket)
        {:cont, socket}
    end
  end

  # The reader's views, held for the header too.
  defp load(socket) do
    scope = socket.assigns.current_scope
    views = Store.list(scope)
    shell = socket.assigns[:dashboard_shell] || IxwayWeb.NavState.shell(scope)

    {assign(
       socket,
       :dashboard_shell,
       Map.merge(shell, %{last_space: socket.assigns.last_space, views: SavedViews.header(views)})
     ), views}
  end

  defp params(params, _uri, socket) do
    state = socket.assigns.saved_views
    current = SavedViews.params(state.page, params)

    state =
      %{state | current: current, ignored: SavedViews.ignored(state.page, params)}
      |> locate()

    {:cont, assign(socket, :saved_views, state)}
  end

  # The active view stays active while the reader changes the URL ("·
  # modified"); a URL that is exactly another of their views moves to it.
  defp locate(%{active: active, views: views, current: current} = state) do
    active = active && Enum.find(views, &(&1.id == active.id))

    active =
      cond do
        active && active.params == current -> active
        match = Enum.find(views, &(&1.params == current)) -> match
        true -> active
      end

    %{state | active: active, modified?: not is_nil(active) and active.params != current}
  end

  defp event("clear", _params, socket),
    do: {:cont, update_state(socket, &%{&1 | active: nil, modified?: false})}

  defp event("saved_view:" <> action, params, socket), do: {:halt, handle(action, params, socket)}
  defp event(_event, _params, socket), do: {:cont, socket}

  defp handle("new", _params, socket),
    do: update_state(socket, &%{&1 | dialog: :save, error: nil})

  defp handle("rename_open", %{"id" => id}, socket) do
    case own(socket, id) do
      nil -> missing(socket)
      view -> update_state(socket, &%{&1 | dialog: {:rename, view}, error: nil})
    end
  end

  defp handle("close", _params, socket),
    do: update_state(socket, &%{&1 | dialog: nil, error: nil})

  defp handle("save", %{"name" => name}, socket) do
    state = socket.assigns.saved_views
    page_id = Atom.to_string(state.page.id)

    case Store.save(socket.assigns.current_scope, page_id, name, state.current) do
      {:ok, view} ->
        socket
        |> reload(view)
        |> put_flash(:info, "Saved view “#{view.name}”.")

      {:error, reason} ->
        update_state(socket, &%{&1 | error: message(reason)})
    end
  end

  # Update moves a view to this page's URL, so only a view of this page.
  defp handle("update", %{"id" => id}, socket) do
    state = socket.assigns.saved_views
    page_id = Atom.to_string(state.page.id)

    with %{page: ^page_id} <- own(socket, id),
         {:ok, view} <- Store.update(socket.assigns.current_scope, id, %{params: state.current}) do
      socket |> reload(view) |> put_flash(:info, "Updated “#{view.name}”.")
    else
      {:error, reason} -> put_flash(socket, :error, message(reason))
      _missing -> missing(socket)
    end
  end

  defp handle("rename", %{"view_id" => id, "name" => name}, socket) do
    case Store.update(socket.assigns.current_scope, id, %{name: name}) do
      {:ok, view} ->
        active = socket.assigns.saved_views.active
        reload(socket, if(active && active.id == view.id, do: view, else: active))

      {:error, :not_found} ->
        missing(socket)

      {:error, reason} ->
        update_state(socket, &%{&1 | error: message(reason)})
    end
  end

  # Revert patches to the view's own address on this page: a view of another
  # page is not this control's to open.
  defp handle("revert", %{"id" => id}, socket) do
    page_id = Atom.to_string(socket.assigns.saved_views.page.id)

    case own(socket, id) do
      %{page: ^page_id} = view ->
        push_patch(socket, to: SavedViews.address(view))

      _other ->
        missing(socket)
    end
  end

  defp handle("delete", %{"id" => id}, socket) do
    case Store.delete(socket.assigns.current_scope, id) do
      :ok ->
        active = socket.assigns.saved_views.active

        socket
        |> reload(if(active && active.id != id, do: active))
        |> put_flash(:info, "Deleted the view.")

      {:error, _reason} ->
        missing(socket)
    end
  end

  defp handle(_action, _params, socket), do: socket

  defp own(socket, id), do: Store.get(socket.assigns.current_scope, id)

  defp missing(socket),
    do:
      socket
      |> update_state(&%{&1 | dialog: nil, error: nil})
      |> put_flash(:error, "That view no longer exists.")

  # After a write: the reader's lists again, the header's included, with
  # `active` as the view the page is now on.
  defp reload(socket, active) do
    {socket, views} = load(socket)
    page_id = Atom.to_string(socket.assigns.saved_views.page.id)

    update_state(socket, fn state ->
      locate(%{
        state
        | views: Enum.filter(views, &(&1.page == page_id)),
          active: active,
          dialog: nil,
          error: nil
      })
    end)
  end

  defp update_state(socket, fun),
    do: assign(socket, :saved_views, fun.(socket.assigns.saved_views))

  @doc "A refused write, in words for the dialog or a flash."
  @spec message(reason :: term()) :: String.t()
  def message(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, _opts} -> message end)
    |> Enum.map_join("; ", fn {field, messages} ->
      "#{Phoenix.Naming.humanize(field)}: #{Enum.join(messages, ", ")}"
    end)
  end

  def message(:params_too_large), do: "This page's address is too long to save."

  def message(:credential_in_view),
    do: "The name or filters hold something that looks like a credential."

  def message(:invalid_params), do: "This page's address cannot be saved."
  def message(:not_found), do: "That view no longer exists."
  def message(_reason), do: "Your current permissions cannot perform this action."
end
