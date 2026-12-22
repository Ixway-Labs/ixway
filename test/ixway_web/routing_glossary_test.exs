defmodule IxwayWeb.RoutingGlossaryTest do
  use ExUnit.Case, async: true

  alias IxwayWeb.RoutingGlossary

  # The routing panels' tooltips and the glossary page are one text: every
  # entry is a row of `docs/configure/glossary.md`, so they cannot diverge.
  test "every entry is the glossary page's row for its label" do
    page = Map.new(Ixway.Docs.glossary(), &{&1.term, &1.definition})

    for {key, label, definition} <- RoutingGlossary.entries() do
      assert Map.fetch(page, label) == {:ok, definition},
             "#{inspect(key)} (#{label}) differs from the glossary page"
    end
  end

  test "minimum quality is the capability floor, and the requested tier is its own term" do
    assert RoutingGlossary.label(:minimum_quality) == "Minimum quality"
    assert RoutingGlossary.definition(:minimum_quality) =~ "no declared class are excluded"

    assert RoutingGlossary.label(:requested_tier) == "Requested tier"
    assert RoutingGlossary.definition(:requested_tier) =~ "floor (default) or a hint"
  end

  test "an unknown term raises" do
    assert_raise ArgumentError, fn -> RoutingGlossary.label(:no_such_term) end
  end
end
