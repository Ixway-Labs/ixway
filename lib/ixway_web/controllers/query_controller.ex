defmodule IxwayWeb.QueryController do
  @moduledoc """
  The query surface over the admin bearer (ADR-0068): `GET
  /api/admin/query/describe` publishes the model, `POST /api/admin/query`
  runs a spec — the two calls Ask is built against.

  The body of a run *is* the spec map (`Ixway.Query.Spec`); the scope is
  current bearer authority with project and disclosure restrictions (ADR-0149).
  Named services use their verified identity for the per-caller semaphore;
  deployment recovery retains its separate universal scope. Answers `200
  {data: result}` or ixway's error
  envelope (`IxwayWeb.ErrorEnvelope`, ADR-0136) with these types:
  `422 invalid_spec` (`details.problems` is `[{path, message}]`),
  `429 busy` (a query already in flight, or the pool shed us),
  `504 timeout` (the server's statement timeout),
  `503 disabled` (`query.enabled` is off), and
  `502 query_failed` (`details.reason` is at most the SQLSTATE condition name).
  """

  use IxwayWeb, :controller

  alias Ixway.Query
  alias Ixway.Query.{Presenter, Problem}
  alias IxwayWeb.ErrorEnvelope

  @doc "Describes the query model available to the authenticated reader."
  @spec describe(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def describe(conn, _params),
    do: json(conn, %{data: Query.describe(conn.assigns.admin_query_scope)})

  @doc "Runs a validated query within the reader's population and disclosure limits."
  @spec run(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def run(conn, params) do
    spec = Map.drop(params, ["_json"]) |> then(&if(&1 == %{}, do: params["_json"], else: &1))

    case Query.run(spec, conn.assigns.admin_query_scope) do
      {:ok, result} ->
        json(conn, %{data: Presenter.to_map(result)})

      {:error, {:invalid, problems}} ->
        problems = Enum.map(problems, &Problem.to_map/1)

        ErrorEnvelope.reply(
          conn,
          :invalid_spec,
          "The query spec is invalid: " <>
            Enum.map_join(problems, "; ", &"#{&1.path} #{&1.message}") <> ".",
          %{"problems" => problems}
        )

      {:error, :busy} ->
        ErrorEnvelope.reply(
          conn,
          :busy,
          "Another query is already running, or the database is busy. Wait for it to " <>
            "finish, then retry."
        )

      {:error, :timeout} ->
        ErrorEnvelope.reply(
          conn,
          :timeout,
          "The query ran past the server's time limit and was stopped. Narrow the time " <>
            "window or the grouping and run it again."
        )

      {:error, :disabled} ->
        ErrorEnvelope.reply(
          conn,
          :disabled,
          "The query surface is turned off on this instance. An operator can turn it on " <>
            "in Settings."
        )

      {:error, {:error, reason}} ->
        ErrorEnvelope.reply(
          conn,
          :query_failed,
          "The database refused the query. Retry, and if it keeps failing, check the ixway " <>
            "server log.",
          failure_details(reason)
        )
    end
  end

  @doc false
  # Only the SQLSTATE condition name crosses the API. A Postgres message or
  # detail can quote row values the caller's scope or disclosure does not cover.
  @spec failure_details(reason :: term()) :: map() | nil
  def failure_details(%Postgrex.Error{postgres: %{code: code}}) when is_atom(code),
    do: %{"reason" => Atom.to_string(code)}

  def failure_details(_reason), do: nil
end
