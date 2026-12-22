defmodule IxwayWeb.WorkforceOutputs do
  @moduledoc """
  The outputs line of the Workforce page's summary row (ADR-0067 slice 2;
  ADR-0067 §7.2): "$X → N commits, M PRs across R repositories" for the
  level shown, and the way into `/outputs` narrowed to the same node and
  window. The repositories, kinds and recent outputs are `/outputs`' own.

  Cost is the producing turns' billed total beside the output count — a
  denominator shown, never a cost per output (ADR-0034's no-score rule,
  restated by ADR-0067). Every number is `Ixway.Org.products/2`'s, read
  through the request that served the producing turn, so a person's
  outputs are the ones their own turns made.

  A per-person row falls under ADR-0066's gate: the page parks a refused
  `principal=` before this renders, and what remains here is counts,
  repositories and kinds — Tier 1 locator-class data, never the prose the
  narratives switch withholds.
  """

  use Phoenix.Component
  use IxwayWeb, :verified_routes

  import IxwayWeb.DashboardComponents, only: [info: 1]
  import IxwayWeb.DashboardMetrics, only: [money: 1]

  alias Ixway.Query.Filter
  alias IxwayWeb.Drill

  attr :products, :map, required: true, doc: "`Ixway.Org.products/2`"
  attr :scope_filter, Filter, required: true, doc: "the node shown, without the window"
  attr :ctx, :map, required: true, doc: "the page's drill context: window and origin"

  @doc "The outputs line, drilling into `/outputs` over the same node and window."
  @spec outputs_tile(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def outputs_tile(assigns) do
    assigns =
      assigns
      |> assign(:outputs_href, outputs_href(assigns.scope_filter, [], assigns.ctx))
      |> assign(:summary, summary(assigns.products))

    ~H"""
    <span class="inline-flex flex-wrap items-baseline gap-x-1.5">
      <.link id="workforce-summary-outputs" navigate={@outputs_href} class="link link-hover">
        <span class="text-base-content/60">{IxwayWeb.Terms.measure(:spend)} on outputs</span>
        <span id="workforce-outputs-tile" class="font-medium">
          <.money
            compact
            amount={@products.turn_cost_usd}
            unpriced_count={@products.producing_unpriced_requests}
          />
        </span>
        <span class="text-base-content/60">
          · {if @products.output_count > 0, do: @summary, else: "nothing minted"}
        </span>
      </.link>
      <.info label="About outputs cost">
        Cost of the {@products.producing_turns} producing {plural(@products.producing_turns, "turn")} billed: a denominator, not a price per output.
        <span :if={@products.producing_unpriced_requests > 0}>
          {@products.producing_unpriced_requests} unpriced {plural(
            @products.producing_unpriced_requests,
            "request"
          )}.
        </span>
      </.info>
    </span>
    """
  end

  # "24 commits, 7 PRs across 4 repositories" — kinds in the order the
  # reader counted them, the repository count from the top list, which is
  # capped: past the cap it reads "10+ repositories".
  defp summary(products) do
    kinds =
      Enum.map_join(products.outputs, ", ", fn %{kind: kind, count: count} ->
        "#{count} #{IxwayWeb.Terms.output_kind(kind, count)}"
      end)

    repositories = length(products.repositories)

    case repositories do
      0 -> kinds
      n -> "#{kinds} across #{n} #{plural(n, "repository")}"
    end
  end

  defp outputs_href(scope_filter, extra, ctx) do
    scope_filter
    |> Filter.clauses()
    |> Enum.concat(extra)
    |> Enum.reduce(Filter.new(:outputs), &Filter.put(&2, &1))
    |> then(&Drill.to({:outputs, &1}, ctx))
  end

  defp plural(1, noun), do: noun
  defp plural(_count, "repository"), do: "repositories"
  defp plural(_count, noun), do: noun <> "s"
end
