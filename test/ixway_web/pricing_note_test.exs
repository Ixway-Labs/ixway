defmodule IxwayWeb.PricingNoteTest do
  @moduledoc """
  `IxwayWeb.PricingNote`: one line of how a request is priced, and a link to
  the page that explains it, on every surface that sets or reads a price.

  The surfaces cannot disagree because each renders this component, and the
  places a price is set that it names must exist. They are both on
  Pricing › Prices; the route tariff link used to point at a Traffic flow
  panel that no longer renders.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias IxwayWeb.PricingNote

  describe "note/1" do
    test "is one line, names the table's whole precedence, and links to the docs" do
      html = render_component(&PricingNote.note/1, id: "note")
      document = LazyHTML.from_fragment(html)

      assert document
             |> LazyHTML.query(~s(a#note-docs[href="/docs/pricing#how-a-request-is-priced"]))
             |> Enum.count() == 1

      text = LazyHTML.text(document)
      assert text =~ "cost unknown"

      # Pricing.Table ranks negotiated > override > amortized > catalogue.
      [negotiated, override, amortized, catalogue] =
        Enum.map(
          ["negotiated", "override", "amortized", "catalogue"],
          fn word -> text |> :binary.match(word) |> elem(0) end
        )

      assert negotiated < override and override < amortized and amortized < catalogue
    end

    test "the places a price is set are Pricing › Prices" do
      assert PricingNote.tariffs_path() == "/configure/pricing#route-tariffs"
      assert PricingNote.overrides_path() == "/configure/pricing#pricing-overrides"
    end
  end

  describe "every pricing surface shows it" do
    setup :register_and_log_in_owner

    test "Spend and Pricing render the one note, and its targets exist", %{conn: conn} do
      {:ok, spend, _html} = live(conn, ~p"/spend")
      assert has_element?(spend, "#spend-pricing-note a", "How a request is priced")

      {:ok, prices, _html} = live(conn, ~p"/configure/pricing?tab=prices")
      assert has_element?(prices, "#prices-pricing-note")
      assert has_element?(prices, "#route-tariffs")
      assert has_element?(prices, "#pricing-overrides")
    end
  end
end
