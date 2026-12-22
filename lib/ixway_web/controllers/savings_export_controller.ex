defmodule IxwayWeb.SavingsExportController do
  @moduledoc """
  `GET /savings/statement.csv?from=…&to=…&<the page's chips>` — the
  savings statement `/savings` shows, as a file a FinOps reader can file.

  The page resolves its period to two instants once and links here with
  them spelled out, so the download is the statement on screen rather than
  one re-bounded against a later clock. Every figure is the page's own
  (`Ixway.Billing.Savings.statement/3`), under the same filter.

  A statement is not a table, so the file is `section,item,value` lines:
  the period and filter first, then the figures, their coverage, the
  methodology versions and the ledger chain ranges an auditor verifies
  against. An amount that could not be priced is a blank value, never `0`.
  Like the page, this is a provisional calculation over the selected
  traffic at recorded prices, not a financial document, and the file says so.
  """

  use IxwayWeb, :controller

  alias Ixway.Access
  alias Ixway.Billing.Savings
  alias Ixway.Query.{Filter, Scope}
  alias IxwayWeb.{AccessPolicy, CSV, Filters, SavingsLive}
  alias Plug.Conn.Query

  @doc "Exports the savings statement for the requested period and filters."
  @spec csv(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def csv(conn, params) do
    if AccessPolicy.org_aggregate?(conn.assigns.current_scope) and
         Access.authorize(conn.assigns.current_scope, :export_aggregate) == :ok do
      export(conn, params)
    else
      conn |> put_status(403) |> text("This export is outside your permissions.")
    end
  end

  defp export(conn, params) do
    scope = Scope.for_caller(conn.assigns.current_scope)
    {dims, opts} = SavingsLive.filter_spec()
    {people?, content?} = AccessPolicy.dimension_disclosure(conn.assigns.current_scope)
    dims = Filters.reader_dims(dims, people?, content?)
    filter = Filters.parse(params, dims, opts)
    now = DateTime.utc_now()
    {from, to} = Filter.time_bounds(filter, now)
    to = to || now
    statement = Savings.statement(from, to, filter: filter)
    where = filter |> Filters.encode(Keyword.delete(opts, :default_window)) |> Query.encode()

    body =
      [["section", "item", "value"] | lines(statement, from, to, where)]
      |> Enum.map_join(&CSV.line/1)

    if Scope.current?(scope) do
      Access.audit(scope.caller, :export_aggregate, "savings", :allowed)

      conn
      |> put_resp_content_type("text/csv")
      |> put_resp_header(
        "content-disposition",
        ~s(attachment; filename="#{CSV.filename("savings-statement", {from, to})}")
      )
      |> put_resp_header("x-ixway-period-from", (from && DateTime.to_iso8601(from)) || "")
      |> put_resp_header("x-ixway-period-to", DateTime.to_iso8601(to))
      |> put_resp_header("x-ixway-filter", where)
      |> send_resp(200, body)
    else
      conn |> put_status(403) |> text("Your access changed before export delivery.")
    end
  end

  @doc false
  @spec lines(
          statement :: map(),
          from :: DateTime.t() | nil,
          to :: DateTime.t(),
          where :: String.t()
        ) ::
          [[term()]]
  def lines(statement, from, to, where) do
    period = [
      ["period", "from", from],
      ["period", "to", to],
      ["period", "filter", where],
      ["period", "status", "provisional — an estimate at recorded prices; not an invoice"]
    ]

    # In `Savings.figures/2`'s order: Saved, Saved net of gateway use (unfloored),
    # Saved after the zero floor. The two items whose meaning changed when
    # the page adopted that order were renamed rather than refilled: the
    # earlier `saved_vs_baseline_floored_usd` floored before subtracting and
    # `saved_vs_baseline_net_of_ixway_usd` was floored, so a reader of an
    # old file and a new one never sees one item id with two meanings.
    figures = [
      ["statement", "saved_vs_baseline_usd", statement.gross_saving_usd],
      ["statement", "saved_net_of_gateway_use_usd", statement.net_saving_usd],
      ["statement", "saved_after_zero_floor_usd", statement.billable_saving_usd],
      ["statement", "baseline_cost_usd", statement.baseline_cost_usd],
      ["statement", "spend_usd", statement.actual_cost_usd],
      ["statement", "note", "a blank amount is unknown, not zero"]
    ]

    coverage = [
      ["coverage", "requests_in_period", statement.requests],
      ["coverage", "priced_customer_requests", statement.billable_requests],
      ["coverage", "excluded_unpriced_actual", statement.coverage.unpriced_actual],
      ["coverage", "excluded_policy_zero_actual", statement.coverage.policy_zero_actual],
      ["coverage", "excluded_estimated_actual", statement.coverage.estimated_actual],
      [
        "coverage",
        "excluded_estimated_actual_usd",
        Map.get(statement.coverage, :estimated_actual_usd)
      ],
      ["coverage", "excluded_unpriced_baseline", statement.coverage.unpriced_baseline],
      ["coverage", "excluded_no_baseline_declared", statement.coverage.no_baseline_declared],
      ["coverage", "ixway_consumed_requests", statement.ixway_consumed.requests],
      ["coverage", "ixway_consumed_spend_usd", statement.ixway_consumed.cost_usd],
      ["coverage", "ixway_consumed_unpriced", statement.ixway_consumed.unpriced]
    ]

    methodology =
      statement.methodology_versions
      |> Enum.sort()
      |> Enum.map(fn {version, rows} -> ["methodology", "v#{version}_rows", rows] end)
      |> Kernel.++(
        statement.baseline_bases
        |> Enum.sort()
        |> Enum.map(fn {basis, rows} -> ["methodology", "#{basis}_basis_rows", rows] end)
      )

    chains =
      Enum.flat_map(statement.chains, fn chain ->
        [
          ["chain", "#{chain.chain_id}_from_seq", chain.from_seq],
          ["chain", "#{chain.chain_id}_to_seq", chain.to_seq],
          ["chain", "#{chain.chain_id}_rows", chain.rows]
        ]
      end)

    period ++ figures ++ coverage ++ methodology ++ chains
  end
end
