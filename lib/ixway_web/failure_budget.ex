defmodule IxwayWeb.FailureBudget do
  @moduledoc """
  Per-source budgets for failed machine credentials on the platform and
  management APIs.

  Only a credential that was presented and failed verification spends. A
  source that exhausts its budget is answered `429 rate_limit_error` before
  any credential is verified, so a valid credential from that source waits
  too. The source is `IxwayWeb.AuthSource`, which honours only configured
  trusted proxies, as sign-in limiting does. Budgets and their cluster
  behaviour live in `Ixway.Accounts.AuthAttempts`.
  """
  import Plug.Conn

  alias Ixway.Accounts.AuthAttempts
  alias IxwayWeb.{AuthSource, ErrorEnvelope}

  @doc "Checks whether this source has used its failed authentication allowance."
  @spec exhausted?(conn :: Plug.Conn.t(), kind :: atom()) :: boolean()
  def exhausted?(conn, kind), do: AuthAttempts.exhausted?(kind, source(conn))

  @doc "Spends one failure for the conn's source. Returns the conn unchanged."
  @spec record_failure(conn :: Plug.Conn.t(), kind :: atom()) :: Plug.Conn.t()
  def record_failure(conn, kind) do
    AuthAttempts.allow?(kind, source(conn))
    conn
  end

  @doc "Responds to an exhausted authentication budget for the given credential kind."
  @spec refuse(conn :: Plug.Conn.t(), kind :: atom()) :: Plug.Conn.t()
  def refuse(conn, kind) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(AuthAttempts.window_seconds(kind)))
    |> ErrorEnvelope.reply(
      :rate_limit_error,
      "Too many failed credentials from this source. Wait for the interval in the " <>
        "retry-after header, then retry with a valid credential."
    )
    |> halt()
  end

  defp source(%Plug.Conn{assigns: %{auth_source: source}}), do: source
  defp source(conn), do: AuthSource.from_conn(conn)
end
