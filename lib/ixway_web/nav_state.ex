defmodule IxwayWeb.NavState do
  @moduledoc """
  Tracks the dashboard sidebar, including the last space in this browser tab.

  Configure is reached from the bottom of every space's sidebar with
  `?from=<space>`, and the Configure sidebar carries it from area to area.
  A patch that drops the parameter keeps the one already known, so the
  reader is returned to where they started rather than to a default.
  """
  import Phoenix.Component, only: [assign: 3]
  require Phoenix.LiveView

  alias Ixway.Feedback
  alias Ixway.Management.Navigation
  alias Ixway.Observe.FeedbackDiagnostics

  @spaces %{"me" => :me, "org" => :org, "gateway" => :gateway}

  @doc "Initializes dashboard navigation and attaches the sidebar hooks to the root view."
  @spec on_mount(
          stage :: :default,
          params :: map() | :not_mounted_at_router,
          session :: map(),
          socket :: Phoenix.LiveView.Socket.t()
        ) :: {:cont, Phoenix.LiveView.Socket.t()}
  def on_mount(:default, _params, _session, socket) do
    socket = assign(socket, :nav_from, nil)

    if socket.parent_pid do
      {:cont, socket}
    else
      # Resolve the shell's existing display-only default before a page can
      # start its async reads in handle_params. First rendering then cannot
      # compete with that read for a database connection.
      IxwayWeb.Layouts.prepare_sidebar_mode(socket.assigns.current_scope.user)

      params =
        if Phoenix.LiveView.connected?(socket), do: Phoenix.LiveView.get_connect_params(socket)

      {:cont,
       socket
       |> assign(:last_space, @spaces[params["last_space"]])
       |> Phoenix.LiveView.attach_hook(:nav_from, :handle_params, fn params, _uri, socket ->
         {:cont, assign(socket, :nav_from, from(params) || socket.assigns.nav_from)}
       end)
       |> Phoenix.LiveView.attach_hook(:sidebar_mode, :handle_event, &sidebar_event/3)
       |> Phoenix.LiveView.attach_hook(:feedback, :handle_async, &feedback_result/3)}
    end
  end

  @doc "Initial display state for the header and sidebar. Signed-out pages have no shell."
  @spec shell(scope :: Ixway.Accounts.Scope.t() | nil) :: map() | nil
  def shell(nil), do: nil

  def shell(scope) do
    Map.put(navigation(scope), :views, %{items: [], total: 0})
  end

  @doc "Refresh navigation after an authority check on a dashboard page."
  @spec refresh(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh(%{assigns: %{dashboard_shell: shell, current_scope: scope}} = socket) do
    assign(socket, :dashboard_shell, Map.merge(shell, navigation(scope)))
  end

  def refresh(socket), do: socket

  defp navigation(scope) do
    %{
      admission: IxwayWeb.AccessPolicy.nav_admission_cached(scope),
      mode: IxwayWeb.Layouts.prepare_sidebar_mode(scope.user),
      portal_url: Navigation.portal_url()
    }
  end

  defp sidebar_event("feedback_diagnostics", _params, socket) do
    {:halt, %{gateway_errors: FeedbackDiagnostics.recent_errors(socket.assigns.current_scope)},
     socket}
  end

  # The relay can take seconds, so it runs beside the page and answers the
  # Feedback hook with a pushed event. A second submit replaces the first task.
  defp sidebar_event("feedback_submit", params, socket) do
    {:halt,
     Phoenix.LiveView.start_async(socket, :feedback_submit, fn -> Feedback.submit(params) end)}
  end

  defp sidebar_event("sidebar_mode", %{"mode" => mode}, socket) when mode in ~w(space all) do
    scope = socket.assigns.current_scope

    update_preference(socket, Ixway.Accounts.set_sidebar_mode(scope.user, mode))
  end

  defp sidebar_event("home_space", %{"space" => space}, socket)
       when space in ~w(me org gateway) do
    update_preference(socket, set_home(socket.assigns.current_scope, space))
  end

  defp sidebar_event(event, _, socket) when event in ~w(sidebar_mode home_space),
    do: {:halt, socket}

  defp sidebar_event(_, _, socket), do: {:cont, socket}

  defp feedback_result(:feedback_submit, result, socket) do
    {:halt, Phoenix.LiveView.push_event(socket, "feedback:result", feedback_reply(result))}
  end

  defp feedback_result(_name, _result, socket), do: {:cont, socket}

  defp feedback_reply({:ok, {:ok, id}}), do: %{ok: true, id: id}
  defp feedback_reply({:ok, {:error, reason}}), do: %{ok: false, message: feedback_error(reason)}
  defp feedback_reply({:exit, _reason}), do: %{ok: false, message: feedback_error(:unavailable)}

  defp feedback_error(:disabled),
    do: "This instance doesn't send feedback. Copy the report instead."

  defp feedback_error(:invalid), do: "Add details of up to 5,000 characters, then try again."
  defp feedback_error(:rejected), do: "The report was refused. Copy it and send it another way."

  defp feedback_error(:rate_limited),
    do: "Too many reports from this instance just now. Wait a minute and try again."

  defp feedback_error(:unavailable),
    do: "Couldn't send the report from this instance. Try again, or copy the report."

  @doc "Saves a home section available to the signed-in user."
  @spec set_home(scope :: Ixway.Accounts.Scope.t(), space :: String.t()) ::
          {:ok, Ixway.Accounts.User.t()} | {:error, :unavailable | Ecto.Changeset.t()}
  def set_home(scope, space) do
    admission = IxwayWeb.AccessPolicy.nav_admission(scope)

    if Atom.to_string(IxwayWeb.AccessPolicy.home_space(space, admission)) == space,
      do: Ixway.Accounts.set_home_space(scope.user, space),
      else: {:error, :unavailable}
  end

  defp update_preference(socket, {:ok, user}) do
    {:halt,
     socket |> assign(:current_scope, %{socket.assigns.current_scope | user: user}) |> refresh()}
  end

  defp update_preference(socket, {:error, _reason}),
    do:
      {:halt,
       Phoenix.LiveView.put_flash(socket, :error, "Could not save your navigation preference.")}

  defp from(%{"from" => from}) when is_binary(from), do: Map.get(@spaces, from)
  defp from(_params), do: nil
end
