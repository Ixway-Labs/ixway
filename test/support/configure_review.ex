defmodule IxwayWeb.ConfigureReview do
  @moduledoc """
  Driving Configure's review bar from a LiveView test (ADR-0248 decision 2):
  a setting form stages its change, and the bar's Save commits the page's
  draft.
  """

  import Phoenix.LiveViewTest

  @doc "Saves the open page's draft as a reader does, with the review bar's Save."
  @spec save_review(view :: struct()) :: String.t()
  def save_review(view), do: view |> element("#review-bar-save") |> render_click()
end
