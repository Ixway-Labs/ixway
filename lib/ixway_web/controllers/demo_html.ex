defmodule IxwayWeb.DemoHTML do
  @moduledoc "Presentation helpers for the fictional workload's illustrative spend."

  use IxwayWeb, :html
  embed_templates "demo_html/*"

  @doc "Formats an illustrative dollar amount and preserves unavailable prices."
  @spec amount(value :: Decimal.t() | nil) :: String.t()
  def amount(nil), do: "Unavailable"
  def amount(value), do: "$" <> Decimal.to_string(Decimal.round(value, 6), :normal)
end
