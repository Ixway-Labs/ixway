defmodule Ixway.Pricing.Iterations do
  @moduledoc """
  Prices provider-reported sampling iterations without adding top-level usage
  again. Main-message usage stays available for context/attribution; each billed
  line records its sampling index and kind. An incomplete request has no total.
  """

  @doc "Prices each reported sampling iteration and charges request-level tool fees only once."
  @spec cost(usage :: map(), price :: (map() -> map())) :: map()
  def cost(%{"billing_iterations" => iterations} = usage, price) do
    costs =
      iterations
      |> Enum.with_index()
      |> Enum.map(fn {iteration, index} ->
        result = price.(Map.delete(iteration, "iteration_type"))

        Map.update!(result, :line_items, fn lines ->
          Enum.map(
            lines,
            &Map.merge(&1, %{
              iteration_index: index,
              iteration_type: iteration["iteration_type"]
            })
          )
        end)
      end)

    # Request-level tool counts already cover the whole response. Price them
    # once outside the sampling loop, never once per iteration or not at all.
    costs = request_fees(costs, usage, price)

    complete =
      usage["usage_complete"] != false and usage["billing_usage_complete"] != false and
        Enum.all?(costs, &(not &1.unpriced))

    lines = Enum.flat_map(costs, & &1.line_items)
    provenances = lines |> Enum.map(& &1.provenance) |> Enum.uniq()

    %{
      cost_usd:
        if(complete, do: Enum.reduce(costs, Decimal.new(0), &Decimal.add(&2, &1.cost_usd))),
      provenance: if(complete, do: provenance(provenances)),
      unpriced: not complete,
      line_items: lines,
      row_ids: if(complete, do: costs |> Enum.flat_map(& &1.row_ids) |> Enum.uniq(), else: [])
    }
  end

  defp request_fees(costs, %{"web_search_requests" => n}, price)
       when is_integer(n) and n > 0,
       do:
         costs ++
           [price.(%{"input_tokens" => 0, "output_tokens" => 0, "web_search_requests" => n})]

  defp request_fees(costs, _, _), do: costs

  defp provenance([]), do: nil
  defp provenance([single]), do: single
  defp provenance(_), do: "mixed"
end
