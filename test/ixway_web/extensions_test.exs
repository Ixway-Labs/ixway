defmodule IxwayWeb.ExtensionsTest do
  use IxwayWeb.ConnCase, async: false
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.MCP.{Context, Grant}
  alias Ixway.MCP.Toolsets.AdminSetup.Readers
  alias Ixway.Operator.{Settings, SettingsCache}

  defmodule Panel do
    use Phoenix.LiveComponent

    def render(assigns) do
      ~H"""
      <section id={@id}>
        <span id="extension-user">{@current_scope.user.id}</span>
        <button phx-click="increment" phx-target={@myself}>Increment</button>
        <span id="extension-count">{assigns[:count] || 0}</span>
      </section>
      """
    end

    def handle_event("increment", _, socket),
      do: {:noreply, Phoenix.Component.assign(socket, :count, (socket.assigns[:count] || 0) + 1)}
  end

  defmodule Extension do
    @behaviour Ixway.Extensions
    def children, do: []
    def component(:account_settings), do: Panel
    def component(:navigation), do: nil
    def init(opts), do: opts
    def call(conn, _), do: Plug.Conn.send_resp(conn, 200, conn.assigns.current_scope.user.id)
  end

  defmodule HostedSetup do
    use Phoenix.LiveComponent
    @behaviour Ixway.Setup.Flow

    @impl true
    def welcome(_scope),
      do: %{
        title: "Welcome to the workspace",
        detail: "Connect a client.",
        action: "Start",
        path: "/configure/setup"
      }

    @impl true
    def progress(_scope),
      do: %{
        title: "Workspace setup",
        steps: [%{id: :connect, label: "Connect a client", state: :done, note: nil, link: nil}],
        next: %{
          title: "Client connected",
          detail: "Choose your workspace settings.",
          action: "Finish",
          path: "/configure/setup"
        },
        complete?: Settings.value!("ask.enabled")
      }

    @impl true
    def setup_status(%{scope: scope}),
      do:
        {:ok,
         %{
           rows: [],
           path_to_first_request: [],
           path_to_first_priced_request: [],
           account: scope.user.id
         }}

    @impl true
    def render(assigns),
      do: ~H"<section id={@id}>Workspace setup for {@current_scope.user.id}</section>"
  end

  defmodule Hosted do
    @behaviour Ixway.Extensions
    defdelegate children(), to: Extension
    defdelegate component(slot), to: Extension
    defdelegate init(opts), to: Extension
    defdelegate call(conn, opts), to: Extension
    def setup_flow, do: HostedSetup
  end

  setup do
    old = Application.get_env(:ixway, Ixway.Extensions)
    Application.delete_env(:ixway, Ixway.Extensions)

    on_exit(fn ->
      if old,
        do: Application.put_env(:ixway, Ixway.Extensions, old),
        else: Application.delete_env(:ixway, Ixway.Extensions)
    end)
  end

  test "standalone settings and extension namespace require no installed module", %{conn: conn} do
    conn = log_in_user(conn, user_fixture())
    assert {:ok, view, _} = live(conn, "/users/settings")
    assert has_element?(view, "#account-settings")
    refute has_element?(view, "#application-extension-account_settings")
    assert response(get(conn, "/extensions/example"), 404) == "Not found"
    assert Ixway.Extensions.children() == []
  end

  test "private components extend the actual settings LiveView without replacing it", %{
    conn: conn
  } do
    Application.put_env(:ixway, Ixway.Extensions, module: Extension)
    user = user_fixture()
    conn = log_in_user(conn, user)
    assert {:ok, view, _} = live(conn, "/users/settings")
    assert has_element?(view, "#account-email-panel")
    assert has_element?(view, "#extension-user", user.id)
    view |> element("#application-extension-account_settings button") |> render_click()
    assert has_element?(view, "#extension-count", "1")
    assert response(get(conn, "/extensions/example"), 200) == user.id
  end

  test "a deployment owns the welcome, checklist, Setup page and MCP status", %{conn: conn} do
    Application.put_env(:ixway, Ixway.Extensions, module: Hosted)
    user = set_password(user_fixture(%{role: "owner"}))

    conn =
      post(conn, "/users/log-in", %{user: %{email: user.email, password: valid_user_password()}})

    {:ok, welcome, _} = live(recycle(conn), redirected_to(conn))
    assert has_element?(welcome, "#first-login-welcome", "Welcome to the workspace")
    {:ok, view, _} = live(log_in_user(build_conn(), user), "/configure/setup")
    assert has_element?(view, "#deployment-setup", user.id)
    refute has_element?(view, "#setup-path")
    Tayori.Test.open_news(view)
    assert has_element?(view, "#panel-setup", "Client connected")
    refute has_element?(view, "#nav-sidebar .ix-setup-complete")
    assert {:ok, _} = Settings.put("ask.enabled", true)
    on_exit(fn -> SettingsCache.delete("ask.enabled") end)
    Tayori.Test.close_news(view)
    Tayori.Test.open_news(view)
    assert has_element?(view, "#nav-sidebar .ix-setup-complete", "Setup complete")

    assert {:ok, %{account: id}} =
             Readers.setup_status(%{}, %Context{
               scope: Ixway.Access.scope(user),
               now: DateTime.utc_now(),
               correlation_id: Ecto.UUID.generate(),
               grant: %Grant{
                 user_id: user.id,
                 token_id: Ecto.UUID.generate(),
                 scopes: MapSet.new([:admin_read]),
                 project_ids: :all,
                 revision: 1,
                 expires_at: DateTime.add(DateTime.utc_now(), 3600)
               }
             })

    assert id == user.id
  end

  test "an installed extension cannot receive an unauthenticated browser", %{conn: conn} do
    Application.put_env(:ixway, Ixway.Extensions, module: Extension)
    assert redirected_to(get(conn, "/extensions/example")) == "/users/log-in"
  end
end
