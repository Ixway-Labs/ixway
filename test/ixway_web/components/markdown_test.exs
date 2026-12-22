defmodule IxwayWeb.MarkdownTest do
  @moduledoc """
  The guide's grammar (`:docs`) as `IxwayWeb.Markdown` parses and draws it.
  Ask's grammar (`:answer`) is held by `IxwayWeb.AskAnswerTest`, unchanged.
  """

  use IxwayWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias IxwayWeb.Markdown

  defp html(text, opts \\ []) do
    render_component(&Markdown.content/1,
      blocks: Markdown.parse(text),
      managed: Keyword.get(opts, :managed, false)
    )
  end

  describe "parse/2 with the docs grammar" do
    test "a heading keeps its level and carries its id" do
      assert [
               {:heading, 2, [{:text, "Locked defaults"}], "locked-defaults"},
               {:heading, 3, _, "dangling"}
             ] =
               Markdown.parse("## Locked defaults {#locked-defaults}\n### Dangling {#dangling}")
    end

    test "emphasis, bold, code and links are inline nodes" do
      assert Markdown.inlines("*one* **two** `three`") == [
               {:em, [{:text, "one"}]},
               {:text, " "},
               {:strong, [{:text, "two"}]},
               {:text, " "},
               {:code, "three"}
             ]
    end

    test "a guide link is rewritten into the app; other links read as their label" do
      assert [{:href, [{:text, "policy"}], "/docs/routing-policy#locked-defaults"}] =
               Markdown.inlines("[policy](routing-policy.md#locked-defaults)")

      assert [{:href, _, "/docs/pricing"}] = Markdown.inlines("[pricing](pricing.md)")
      assert [{:href, _, "#notes"}] = Markdown.inlines("[notes](#notes)")
      assert [{:text, "elsewhere"}] = Markdown.inlines("[elsewhere](https://example.com)")
      assert [{:text, "x"} | _] = Markdown.inlines("[x](javascript:alert(1))")
    end

    test "a list nests one level, and an indented line continues its item" do
      text = """
      1. First
         continues here.
      2. Second:
         - a
         - b
      3. Third
      """

      assert [{:list, :ol, [first, second, third]}] = Markdown.parse(text)
      assert first == {[{:text, "First continues here."}], []}

      assert {[{:text, "Second:"}], [{:list, :ul, [{[{:text, "a"}], []}, {[{:text, "b"}], []}]}]} =
               second

      assert {[{:text, "Third"}], []} = third
    end

    test "notes, standalone blocks and comments" do
      text = """
      > A note
      > on two lines.

      :::standalone
      Only standalone.
      :::

      <!-- doc: summary="x" -->
      After.
      """

      assert [
               {:note, [{:paragraph, [{:text, "A note on two lines."}]}]},
               {:standalone, [{:paragraph, [{:text, "Only standalone."}]}]},
               {:paragraph, [{:text, "After."}]}
             ] = Markdown.parse(text)
    end
  end

  describe "a diagram" do
    @tree {"svg", [{"viewBox", "0 0 300 64"}, {"class", "a\" onload=\"x"}],
           [{"text", [{"class", "d-text"}], ["<script>alert(1)</script>"]}]}

    test "is a block of its own between paragraphs" do
      assert [
               {:paragraph, _},
               {:diagram, "flow", "How it flows."},
               {:paragraph, _}
             ] = Markdown.parse(~s(Before.\n{: diagram="flow" alt="How it flows."}\nAfter.))
    end

    test "draws its tree at natural size, named by its alt text, every value escaped" do
      html =
        render_component(&Markdown.content/1,
          blocks: Markdown.parse(~s({: diagram="flow" alt="How it flows."})),
          diagrams: %{"flow" => @tree}
        )

      doc = LazyHTML.from_fragment(html)
      svg = LazyHTML.query(doc, "figure#diagram-flow.ix-diagram > svg[role=img]")
      assert LazyHTML.attribute(svg, "aria-label") == ["How it flows."]
      assert LazyHTML.attribute(svg, "width") == ["300"]
      assert LazyHTML.attribute(svg, "height") == ["64"]
      assert LazyHTML.attribute(svg, "onload") == []
      assert LazyHTML.attribute(svg, "class") == [~s(a" onload="x)]
      assert LazyHTML.query(doc, "script") |> Enum.count() == 0
      assert LazyHTML.text(LazyHTML.query(doc, "svg text")) == "<script>alert(1)</script>"
    end

    test "a diagram the page does not hold reads as its alt text" do
      html = html(~s({: diagram="missing" alt="How it flows."}))
      doc = LazyHTML.from_fragment(html)
      assert LazyHTML.text(LazyHTML.query(doc, "p#diagram-missing")) == "How it flows."
      assert LazyHTML.query(doc, "svg") |> Enum.count() == 0
    end
  end

  describe "content/1" do
    test "draws headings with their ids, and links into /docs" do
      html = html("## Locked defaults {#locked-defaults}\n\nSee [pricing](pricing.md#overrides).")

      assert html =~ ~s(<h2 id="locked-defaults")
      refute html =~ "{#locked-defaults}"
      assert html =~ ~s(href="/docs/pricing#overrides")
    end

    test "a standalone block shows on a standalone install and not on a managed one" do
      text = "Both.\n\n:::standalone\nYou own the topology.\n:::\n"

      assert html(text) =~ "You own the topology."
      refute html(text, managed: true) =~ "You own the topology."
      assert html(text, managed: true) =~ "Both."
    end

    test "nothing in the text is HTML" do
      html = html("<script>alert(1)</script> and <b>bold</b>")

      assert html =~ "&lt;script&gt;"
      refute html =~ "<script>"
    end

    test "notes, nested lists and emphasis render as themselves" do
      html = html("> Careful.\n\n- *one*\n  - two\n")

      assert html =~ "<aside"
      assert html =~ ~r/<em[^>]*>one<\/em>/
      assert html =~ ~r/<ul[^>]*>.*<li[^>]*>.*<ul/s
    end
  end
end
