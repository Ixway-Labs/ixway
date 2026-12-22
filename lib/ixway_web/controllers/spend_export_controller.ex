defmodule IxwayWeb.SpendExportController do
  @moduledoc """
  `GET /spend/export.csv?table=models|keys|people&<the page's filter>` —
  one of `/spend`'s tables as CSV, in the authenticated browser pipeline.

  The filter is the page's own URL, read by the same codec with the same
  allowlist, and the rows come from `IxwayWeb.SpendTables` — the function
  the page draws with — so the file holds the rows on screen: the same
  window, the same chips, an Unpriced column beside Spend, and a total line
  that the rows sum to. An unpriced spend is a blank cell, never a `0`.

  The period travels with the file. The filename carries its UTC dates,
  and three headers carry what a filename cannot: `x-ixway-period-from`,
  `x-ixway-period-to` (ISO-8601, resolved when the file was written) and
  `x-ixway-filter` (the page's filter in its URL form).
  """

  use IxwayWeb, :controller

  alias Ixway.{Access, Org}
  alias Ixway.Query.{Filter, Scope}
  alias IxwayWeb.{AccessPolicy, CSV, Filters, SpendLive, SpendTables}
  alias Plug.Conn.Query

  @names %{"models" => "by-model", "keys" => "by-key", "people" => "by-person"}

  @doc "Downloads the selected table with the spend page's current filters."
  @spec csv(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def csv(conn, %{"table" => table} = params) do
    cond do
      not permitted?(conn.assigns.current_scope) ->
        conn |> put_status(403) |> text("This export is outside your permissions.")

      table not in SpendTables.tables() ->
        unknown(conn)

      # Named people are not aggregate figures (ADR-0214).
      table == "people" and not AccessPolicy.org_people?(conn.assigns.current_scope) ->
        conn |> put_status(403) |> text("This export is outside your permissions.")

      true ->
        export(conn, table, params, Scope.for_caller(conn.assigns.current_scope))
    end
  end

  def csv(conn, _params), do: unknown(conn)

  defp permitted?(caller),
    do: AccessPolicy.org_aggregate?(caller) and Access.authorize(caller, :export_aggregate) == :ok

  defp export(conn, table, params, scope) do
    {dims, opts} = SpendLive.filter_spec()
    {people?, content?} = AccessPolicy.dimension_disclosure(conn.assigns.current_scope)
    dims = Filters.reader_dims(dims, people?, content?)
    opts = Keyword.put(opts, :page_params, ["table"])
    filter = Filters.parse(params, dims, opts)
    now = DateTime.utc_now()
    {from, to} = Filter.time_bounds(filter, now)
    to = to || now
    rows = SpendTables.csv_rows(table, SpendTables.snapshot(filter), Org.global_mapping())

    if Scope.current?(scope) and permitted?(scope.caller) do
      Access.audit(scope.caller, :export_aggregate, "spend", :allowed)
      deliver(conn, table, rows, filter, opts, {from, to})
    else
      conn |> put_status(403) |> text("Your access changed before export delivery.")
    end
  end

  defp deliver(conn, table, rows, filter, opts, {from, to}) do
    conn
    |> put_resp_content_type("text/csv")
    |> put_resp_header(
      "content-disposition",
      ~s(attachment; filename="#{CSV.filename("spend-" <> @names[table], {from, to})}")
    )
    |> put_resp_header("x-ixway-period-from", (from && DateTime.to_iso8601(from)) || "")
    |> put_resp_header("x-ixway-period-to", DateTime.to_iso8601(to))
    |> put_resp_header("x-ixway-filter", filter_header(filter, opts))
    |> send_resp(200, Enum.map_join(rows, &CSV.line/1))
  end

  # The window is spelled even when it is the page's default, which the
  # page's own URL leaves out: a file read next month has no default.
  defp filter_header(filter, opts),
    do: filter |> Filters.encode(Keyword.delete(opts, :default_window)) |> Query.encode()

  defp unknown(conn) do
    conn
    |> put_status(422)
    |> text("table must be one of: " <> Enum.join(SpendTables.tables(), ", "))
  end
end
