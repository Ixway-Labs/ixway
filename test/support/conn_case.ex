defmodule IxwayWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use IxwayWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  alias Ixway.Accounts.Scope

  using do
    quote do
      # The default endpoint for testing
      @endpoint IxwayWeb.Endpoint

      use IxwayWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import IxwayWeb.ConnCase
    end
  end

  setup tags do
    Ixway.DataCase.setup_sandbox(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc "The global command palette results for a reader's query."
  def palette_search(view, query), do: Jumon.Test.search(view, query, id: "platform-commands")

  @doc "Links returned by the global command palette."
  def palette_paths(view, query) do
    for %{"perform" => %{"to" => path}} <- palette_search(view, query), do: path
  end

  @doc """
  Checks that a mounted page skips every dynamic expression for the given assign
  change. Run this after the relevant data has loaded. The socket stays untouched.
  """
  def assert_no_page_diff(view, changes \\ [unrelated_update: true]) do
    socket = :sys.get_state(view.pid).socket
    assigns = Phoenix.Component.assign(%{socket.assigns | __changed__: %{}}, changes)
    keys = Map.keys(assigns.__changed__)
    assert keys != [], "The probe must change at least one assign"

    rendered = socket.view.render(assigns)

    assert Enum.all?(rendered.dynamic.(true), &is_nil/1),
           "#{inspect(socket.view)} rendered page content when only #{inspect(keys)} changed. " <>
             "Check which assigns the template passes into each component."
  end

  @doc """
  Like `register_and_log_in_user/1`, for an owner: the only role that opens
  Data & privacy and Access besides a security admin (ADR-0214).
  """
  def register_and_log_in_owner(%{conn: conn} = context) do
    user = Ixway.AccountsFixtures.user_fixture(%{role: "owner"})
    scope = Scope.for_user(user)

    opts =
      context
      |> Map.take([:token_method])
      |> Enum.into([])

    %{conn: log_in_user(conn, user, opts), user: user, scope: scope}
  end

  @doc """
  Setup helper that registers and logs in users.

      setup :register_and_log_in_user

  It stores an updated connection and a registered user in the
  test context.
  """
  def register_and_log_in_user(%{conn: conn} = context) do
    user = Ixway.AccountsFixtures.user_fixture()
    scope = Scope.for_user(user)

    opts =
      context
      |> Map.take([:token_method])
      |> Enum.into([])

    %{conn: log_in_user(conn, user, opts), user: user, scope: scope}
  end

  @doc """
  Logs the given `user` into the `conn`.

  It returns an updated `conn`.
  """
  def log_in_user(conn, user, opts \\ []) do
    token = Ixway.Accounts.generate_user_session_token(user)

    if method = opts[:token_method],
      do: Ixway.AccountsFixtures.override_session_method(token, method)

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session(:user_token, token)
  end
end
