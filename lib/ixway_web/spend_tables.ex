defmodule IxwayWeb.SpendTables do
  @moduledoc """
  The rows of `/spend`'s three tables — by model and backend, by key, by
  person — as the page draws them and as `IxwayWeb.SpendExportController`
  writes them, from one function so the two cannot disagree.

  An export that re-derived its rows would be a second implementation of
  the page, and the first thing a FinOps reader does with a CSV is hold it
  up against the table it came from. Both read the same snapshot for the
  same filter (`snapshot/1`: the fold for an unfiltered rolling window, the
  query lane for anything else, exactly as the page chooses) and shape it
  here. Every row keeps its unpriced count beside its spend, and an
  unpriced spend is `nil` — a blank cell in the CSV, never `0`. Every row
  also keeps its spend's parts apart (`Ixway.Observe.CostParts`): declared,
  estimated by the pricing policy, and requests at $0.00 by policy.

  Token columns: the page's "Tokens in" is Input (`total_input_tokens`,
  `Ixway.Observe.InputTokens`), nil — a blank cell — while any hour in the
  window was folded before the rollups recorded it. The CSV keeps
  `input_tokens` as the providers' raw meter for existing readers and adds
  `total_input_tokens` last, the figure the page shows.
  """

  alias Ixway.Observe.{CostParts, InputTokens, Overview, Slice}
  alias Ixway.Org
  alias Ixway.Query.Filter
  alias IxwayWeb.OverviewShared

  @tables ~w(models keys people)

  @typedoc "One exportable table on the page."
  @type table :: String.t()

  @doc "The page's exportable tables, by the name the export URL carries."
  @spec tables() :: [table()]
  def tables, do: @tables

  @doc """
  The snapshot the page would draw for `filter`: the fold's for a window
  the fold maintains with no clauses, the query lane's otherwise.
  """
  @spec snapshot(filter :: Filter.t()) :: map()
  def snapshot(%Filter{} = filter) do
    case OverviewShared.lane(filter) do
      {:fold, window} -> Overview.snapshot(window)
      :query -> Slice.read(filter, figures: [:summary, :models, :keys, :identities])
    end
  end

  @doc """
  Each folded identity slice resolved to its person through the roster
  (`Ixway.Org.fold_slices/3`), so the table conserves exactly as the raw
  slice did: a principal row per (person, unit), plus one unattributed row
  for the requests nobody has claimed. Requests under a principal with no
  unit still show — the unit column is simply blank.
  """
  @spec people_rows(identities :: [map()], mapping :: Org.Mapping.t()) :: [map()]
  def people_rows(identities, mapping) do
    spend = Org.fold_slices(identities, mapping)

    rows =
      spend.principals
      |> Enum.map(fn row ->
        %{
          value: row.principal.id,
          label: row.principal.display_name,
          kind: row.principal.kind,
          unit: row.unit && row.unit.name,
          identities: length(row.identities),
          requests: row.totals.requests,
          unpriced: row.totals.unpriced,
          cost_usd: row.totals.cost_usd,
          input_tokens: row.totals.input_tokens,
          output_tokens: row.totals.output_tokens
        }
        |> Map.merge(CostParts.sum([row.totals]))
        |> Map.merge(input_figures(row.totals))
      end)
      |> Enum.sort(&(usd_order(&1.cost_usd, &2.cost_usd) != :lt))

    unattributed = spend.unattributed.totals

    if unattributed.requests > 0 do
      rows ++
        [
          %{
            value: nil,
            label: IxwayWeb.Terms.missing(:person),
            kind: nil,
            unit: nil,
            identities: length(spend.unattributed.identities),
            requests: unattributed.requests,
            unpriced: unattributed.unpriced,
            cost_usd: unattributed.cost_usd,
            input_tokens: unattributed.input_tokens,
            output_tokens: unattributed.output_tokens
          }
          |> Map.merge(CostParts.sum([unattributed]))
          |> Map.merge(input_figures(unattributed))
        ]
    else
      rows
    end
  end

  # Already merged and gated by `Ixway.Org`; carried as they are.
  defp input_figures(totals),
    do: Map.take(totals, [:input_unknown_rows | InputTokens.columns()])

  # Descending by dollars; unpriced after priced. `Decimal` values do not
  # order by struct comparison.
  defp usd_order(nil, nil), do: :eq
  defp usd_order(nil, _priced), do: :lt
  defp usd_order(_priced, nil), do: :gt
  defp usd_order(a, b), do: Decimal.compare(a, b)

  @doc """
  One table as CSV cells: the header, a line per row the page draws, and
  a total line from the same snapshot's summary — which the rows sum to,
  because every request lands in exactly one row of each table.
  """
  @spec csv_rows(table :: table(), snapshot :: map(), mapping :: Org.Mapping.t()) :: [[term()]]
  def csv_rows("models", snapshot, _mapping) do
    header = ["model", "backend" | figure_header()]

    rows =
      Enum.map(snapshot.models, fn row ->
        [row.model || "unknown", row.backend_id | figures(row)]
      end)

    [header | rows] ++ [["Total", nil | figures(snapshot.summary)]]
  end

  def csv_rows("keys", snapshot, _mapping) do
    header = ["key" | figure_header()]
    rows = Enum.map(snapshot.keys, fn slice -> [slice.label | figures(slice)] end)
    [header | rows] ++ [["Total" | figures(snapshot.summary)]]
  end

  def csv_rows("people", snapshot, mapping) do
    header = ["person", "unit" | figure_header()]

    rows =
      snapshot.identities
      |> people_rows(mapping)
      |> Enum.map(fn row -> [row.label, row.unit | figures(row)] end)

    [header | rows] ++ [["Total", nil | figures(snapshot.summary)]]
  end

  # Spend beside the count of the requests it could not include, then its
  # parts (ADR-0300): `spend_usd` is `declared_usd` plus `estimated_usd`, the
  # estimate the pricing policy supplied, never an invoice; and
  # `policy_zero_requests` are counted in it at $0.00 by policy. A blank
  # spend leaves its parts blank too. `total_input_tokens` (Input) is last so
  # a reader indexing the earlier columns is undisturbed; blank when unknown.
  defp figure_header,
    do: [
      "requests",
      "input_tokens",
      "output_tokens",
      "unpriced_requests",
      "spend_usd",
      "declared_usd",
      "estimated_usd",
      "policy_zero_requests",
      "total_input_tokens"
    ]

  defp figures(row) do
    %{estimated_usd: estimated, policy_zero: policy_zero} = CostParts.labels(row)

    [
      row.requests,
      row.input_tokens,
      row.output_tokens,
      row.unpriced,
      row.cost_usd,
      CostParts.declared_usd(row.cost_usd, estimated),
      row.cost_usd && (estimated || Decimal.new(0)),
      policy_zero,
      Map.get(row, :total_input_tokens)
    ]
  end
end
