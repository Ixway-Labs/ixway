defmodule IxwayWeb.ExploreExportController do
  @moduledoc """
  `GET /explore/export.csv?spec=<base64url json>` — a query result as CSV
  (ADR-0068, saved queries and export), in the authenticated browser pipeline.

  The spec is re-parsed, re-planned and re-executed under the viewer's own
  `Ixway.Query.Scope`, with the same row and byte caps a run on `/explore`
  gets: an export is a run, never a way around one. Prose columns —
  summaries, purposes, titles — are left out unless the link says
  `prose=true`; a reader exports a table of figures by default and the
  content only on purpose. `x-ixway-truncated` and `x-ixway-more` carry
  what the result would have shown as badges.

  The file says what it covers. Its name carries the entity and the
  period's UTC dates (`ixway-requests-2026-08-26-to-2026-09-25.csv`), so a
  folder of monthly exports sorts and never collides, and three headers
  carry what a name cannot: `x-ixway-period-from` and `x-ixway-period-to`
  (the bounds the planner resolved, ISO-8601) and `x-ixway-filter` (the
  spec's `where`, as JSON).

  Cells are encoded by `IxwayWeb.CSV`.
  """

  use IxwayWeb, :controller

  alias Ixway.Access
  alias Ixway.Query
  alias Ixway.Query.{Disclosure, Filter, Model, Scope}
  alias IxwayWeb.CSV

  @doc "Executes the submitted query under the current reader's scope and exports the result as CSV."
  @spec csv(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def csv(conn, %{"spec" => encoded} = params) do
    scope = Scope.for_caller(conn.assigns.current_scope)

    scope =
      if is_list(params["projects"]), do: Scope.restrict(scope, params["projects"]), else: scope

    action = if params["prose"] in ["true", "1"], do: :export_content, else: :export_aggregate

    with :ok <- authorize_export(conn.assigns.current_scope, scope, action),
         {:ok, json} <- Base.url_decode64(encoded, padding: false),
         {:ok, %{} = map} <- Jason.decode(json),
         {:ok, result} <- Query.run(map, scope) do
      Access.audit(scope.caller, action, to_string(result.entity), :allowed)
      prose? = params["prose"] in ["true", "1"]

      columns =
        Enum.reject(
          result.columns,
          &((Disclosure.content_field?(Model.field(result.entity, &1.field)) or &1.type == :prose) and
              not prose?)
        )

      names = Enum.map(columns, & &1.name)

      {from, to} = bounds(result)

      conn =
        conn
        |> put_resp_content_type("text/csv")
        |> put_resp_header(
          "content-disposition",
          ~s(attachment; filename="#{CSV.filename(to_string(result.entity), {from, to})}")
        )
        |> put_resp_header("x-ixway-period-from", (from && DateTime.to_iso8601(from)) || "")
        |> put_resp_header("x-ixway-period-to", DateTime.to_iso8601(to))
        |> put_resp_header("x-ixway-filter", where_header(result.spec.filter))
        |> put_resp_header("x-ixway-truncated", to_string(result.truncated))
        |> put_resp_header("x-ixway-more", to_string(result.more))
        |> send_chunked(200)

      {:ok, conn} = chunk(conn, line(names))
      stream_rows(conn, result.rows, names, scope, action)
    else
      {:error, :forbidden} ->
        Access.audit(conn.assigns.current_scope, action, nil, :denied)
        text_error(conn, 403, "This export is outside your permissions.")

      {:error, {:invalid, problems}} ->
        text_error(conn, 422, Enum.map_join(problems, "\n", &"#{&1.path}: #{&1.message}"))

      {:error, :busy} ->
        text_error(conn, 429, "a query is already running for you")

      {:error, :timeout} ->
        text_error(conn, 504, "the server cancelled the query at its statement timeout")

      {:error, :disabled} ->
        text_error(conn, 503, "the query surface is off")

      {:error, {:error, _reason}} ->
        text_error(conn, 502, "the query failed")

      _not_a_spec ->
        text_error(conn, 422, "spec is not a base64url-encoded JSON object")
    end
  end

  def csv(conn, _params), do: text_error(conn, 422, "spec is required")

  defp authorize_export(caller, %{projects: [_ | _] = projects}, action)
       when is_list(projects) do
    if Enum.all?(projects, &(Access.authorize(caller, action, &1) == :ok)),
      do: :ok,
      else: {:error, :forbidden}
  end

  defp authorize_export(_caller, _scope, _action), do: {:error, :forbidden}

  # A closed connection ends the stream; there is nobody to tell.
  defp stream_rows(conn, rows, names, scope, action) do
    Enum.reduce_while(rows, conn, &stream_row(&1, &2, names, scope, action))
  end

  defp stream_row(row, conn, names, scope, action) do
    if Scope.current?(scope) and authorize_export(scope.caller, scope, action) == :ok,
      do: chunk_result(chunk(conn, line(Enum.map(names, &row[&1]))), conn),
      else: {:halt, conn}
  end

  defp chunk_result({:ok, conn}, _previous), do: {:cont, conn}
  defp chunk_result({:error, _closed}, conn), do: {:halt, conn}

  defp text_error(conn, status, message), do: conn |> put_status(status) |> text(message)

  # The bounds the plan resolved; an entity with no time column, or a
  # lookup with no window, reads as "start" to the moment of export.
  defp bounds(%{time_bounds: {from, to}}), do: {from, to || DateTime.utc_now()}
  defp bounds(_result), do: {nil, DateTime.utc_now()}

  defp where_header(%Filter{} = filter) do
    case Filter.to_map(filter)["where"] do
      nil -> ""
      where -> Jason.encode!(where, escape: :unicode_safe)
    end
  end

  defp where_header(_none), do: ""

  @doc "One CSV line, quoted where a cell needs it. See `IxwayWeb.CSV.line/1`."
  @spec line(cells :: [term()]) :: String.t()
  defdelegate line(cells), to: CSV
end
