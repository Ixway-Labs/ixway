defmodule IxwayWeb.SidebarModeController do
  @moduledoc """
  Stores the account's sidebar preference (`users.sidebar_mode`) from the
  user menu's form, then returns to the page it was posted from.

  The dashboard updates sidebar mode in its LiveView. This endpoint also
  accepts ordinary form submissions from the signed-in shell.
  """
  use IxwayWeb, :controller

  alias Ixway.Accounts

  @doc "Stores the signed-in account's sidebar display preference."
  @spec update(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def update(conn, %{"mode" => mode}) when mode in ~w(space all) do
    {:ok, _user} = Accounts.set_sidebar_mode(conn.assigns.current_scope.user, mode)
    redirect(conn, to: back(conn))
  end

  def update(conn, _params), do: redirect(conn, to: back(conn))

  @doc "Stores the account's preferred landing space."
  @spec home(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def home(conn, %{"space" => space}) when space in ~w(me org gateway) do
    IxwayWeb.NavState.set_home(conn.assigns.current_scope, space)
    redirect(conn, to: back(conn))
  end

  def home(conn, _params), do: redirect(conn, to: back(conn))

  # Back to the referring page on this host, else home. Only a path: a
  # referer is client-supplied.
  defp back(conn) do
    with [referer | _] <- get_req_header(conn, "referer"),
         %URI{path: "/" <> _ = path, query: query} <- URI.parse(referer),
         false <- String.starts_with?(path, "//") do
      path <> if(query, do: "?" <> query, else: "")
    else
      _ -> ~p"/"
    end
  end
end
