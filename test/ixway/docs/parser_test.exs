defmodule Ixway.Docs.ParserTest do
  @moduledoc """
  The authoring rules of `docs/configure/README.md`,
  as the parser holds them. A page that breaks one must fail the build at the
  file and line that broke it, so every malformed fixture under
  `test/support/docs/malformed/` is asserted to raise a `CompileError` there.
  """

  use ExUnit.Case, async: true

  alias ExDoc.Markdown.Earmark
  alias Ixway.Docs.{Diagram, Parser}

  @support Path.expand("../../support/docs", __DIR__)

  defp fixture(dir, name), do: Path.join([@support, dir, name])

  defp parse(dir, name),
    do: Parser.parse!(fixture(dir, name), File.read!(fixture(dir, name)), &Diagram.read!/3)

  describe "a well-formed page" do
    setup do
      %{page: parse("catalog", "alpha.md")}
    end

    test "has a slug, a title and the prose before its first section", %{page: page} do
      assert page.slug == "alpha"
      assert page.title == "Alpha routing"
      assert page.intro == "What this page covers, before its first section."
    end

    test "published Markdown attributes preserve in-app sections and ExDoc anchors", %{page: page} do
      path = fixture("catalog", "alpha.md")

      source =
        Enum.reduce(page.anchors, File.read!(path), fn anchor, source ->
          String.replace(source, "{##{anchor}}", "{: ##{anchor}}")
        end)

      assert Parser.parse!(path, source) == page

      anchors =
        for {tag, attrs, _children, _meta} <- Earmark.to_ast(source, []),
            tag in [:h2, :h3],
            do: Keyword.fetch!(attrs, :id)

      assert anchors == page.anchors
    end

    test "has one section per ## and ### heading, with its metadata", %{page: page} do
      assert [locked, dangling, modes] = page.sections

      assert locked.id == "alpha#locked-defaults"
      assert locked.anchor == "locked-defaults"
      assert locked.page == "alpha"
      assert locked.title == "Locked defaults"
      assert locked.summary == "A locked default beats every key beneath it."
      assert locked.keys == ["routing.unknown_model", "ask.mode"]
      assert locked.keywords == ["override", "lock"]
      assert locked.access == :configure_gateway
      assert locked.level == 2
      assert locked.parent == nil
      assert locked.subsections == ["dangling"]

      assert dangling.id == "alpha#dangling"
      assert dangling.level == 3
      assert dangling.parent == "alpha#locked-defaults"
      assert dangling.summary == locked.summary
      assert dangling.keywords == locked.keywords
      assert dangling.access == :configure_gateway
      assert dangling.keys == []

      assert modes.id == "alpha#modes"
      assert modes.keys == []
      assert modes.access == nil
    end

    test "a section's text runs from its heading to the next, without comments",
         %{page: page} do
      [locked, dangling, modes] = page.sections

      assert String.starts_with?(locked.text, "## Locked defaults {#locked-defaults}\n")
      refute locked.text =~ "Dangling"
      refute locked.text =~ "<!--"

      assert dangling.text ==
               "### Dangling defaults {#dangling}\n\nA default that names a missing profile fails open."

      assert modes.text =~ ":::standalone"
      refute modes.text =~ "review"
    end

    test "review comments are dropped and counted", %{page: page} do
      assert page.reviews == 2
      refute page.body =~ "review"
    end

    test "anchors and links ignore fenced code", %{page: page} do
      assert page.anchors == ["locked-defaults", "dangling", "modes"]
      assert Enum.map(page.links, &elem(&1, 0)) == ["beta.md#prompt-cache", "#dangling"]
      assert {"beta.md#prompt-cache", 8} in page.links
    end

    test "the body is the page without its title and metadata lines", %{page: page} do
      refute page.body =~ "# Alpha routing"
      refute page.body =~ "<!--"
      assert page.body =~ "## Locked defaults {#locked-defaults}"
    end
  end

  describe "the glossary" do
    test "is one entry per table row, outside fenced code" do
      page = parse("catalog", "glossary.md")

      assert Parser.glossary(page) == [
               %{
                 term: "Routing profile",
                 code: "intent",
                 definition: "A stable model name clients send.",
                 see: nil,
                 section: "glossary#routing-terms"
               },
               %{
                 term: "Shadow",
                 code: "mode: :shadow",
                 definition: "The strategy ranks; declared order is sent.",
                 see: nil,
                 section: "glossary#routing-terms"
               }
             ]
    end

    test "reads the definition and the linked section by header" do
      source = """
      # Glossary

      ## Terms {#terms}
      <!-- doc: summary="Terms." -->

      ### Routing {#routing-terms}

      | Interface label | Code / stored name | One-line meaning | Page |
      |---|---|---|---|
      | Settings store | `operator_settings`, `x` | Saved values. | [How](how-ixway-is-configured.md#layers) |
      """

      assert [entry] = Parser.glossary(Parser.parse!("glossary.md", source))

      assert entry == %{
               term: "Settings store",
               code: "operator_settings, x",
               definition: "Saved values.",
               see: "how-ixway-is-configured#layers",
               section: "glossary#routing-terms"
             }
    end
  end

  describe "a malformed page raises a CompileError at its file and line" do
    for {name, line, reason} <- [
          {"missing-id.md", 3, "explicit id"},
          {"duplicate-id.md", 6, "already used on line 3"},
          {"bad-id.md", 3, "kebab-case"},
          {"unknown-field.md", 4, "unknown metadata field `colour`"},
          {"unquoted-field.md", 4, "malformed metadata"},
          {"repeated-field.md", 4, "`summary` is given twice"},
          {"no-summary.md", 4, "needs a summary"},
          {"missing-metadata.md", 5, "metadata"},
          {"stray-comment.md", 6, "only on the line after a ## or ### heading"},
          {"unclosed-review.md", 6, "open and close on one line"},
          {"no-title.md", 3, "`#` title"},
          {"second-title.md", 3, "second `#` title"},
          {"deep-heading.md", 6, "only ## and ### headings"},
          {"orphan-subsection.md", 3, "before any ## section"},
          {"unclosed-standalone.md", 6, "never closed"},
          {"nested-standalone.md", 7, "nested"},
          {"stray-close.md", 6, "closes no block"},
          {"unknown-block.md", 6, "unknown block `:::managed`"},
          {"heading-in-standalone.md", 7, "inside a :::standalone block"},
          {"unclosed-fence.md", 6, "never closed"},
          {"bad-access.md", 4, "access"},
          {"diagram-missing.md", 6, "diagrams/absent.svg does not exist"},
          {"diagram-no-alt.md", 6, "needs alt text"},
          {"diagram-colour.md", 8, "colour comes from a d-* class"},
          {"diagram-script.md", 6, "element `<script>` is not allowed"},
          {"diagram-wide.md", 6, "too wide for a phone"}
        ] do
      test "#{name}" do
        path = fixture("malformed", unquote(name))

        error =
          assert_raise CompileError, fn ->
            Parser.parse!(path, File.read!(path), &Diagram.read!/3)
          end

        assert error.file == path
        assert error.line == unquote(line)
        assert error.description =~ unquote(reason)
      end
    end
  end

  describe "a diagram" do
    setup do
      %{page: parse("diagram", "drawn.md")}
    end

    test "is read from diagrams/ beside the page, as a tree of what it may draw",
         %{page: page} do
      assert %{"flow" => {"svg", attrs, children}} = page.diagrams
      assert {"viewBox", "0 0 320 120"} in attrs

      assert [
               {"title", [], ["Flow"]},
               {"g", [{"class", "d-box"}], [{"rect", _rect, []}]},
               {"text", text_attrs, ["Request & tools"]},
               {"line", _line, []},
               {"polygon", [{"class", "d-arrow"}, _points], []},
               {"path", path_attrs, []}
             ] = children

      assert {"text-anchor", "middle"} in text_attrs
      assert {"stroke", "currentColor"} in path_attrs
    end

    test "stays in the body for the renderer; the section text says its alt text",
         %{page: page} do
      assert page.body =~ ~s({: diagram="flow" alt="A request enters)
      [flow] = page.sections
      refute flow.text =~ "{: diagram"

      assert flow.text =~
               "Diagram: A request enters, is scored, and leaves on one of two classes."
    end

    test "fails at its line when the caller gives no reader" do
      path = fixture("diagram", "drawn.md")
      error = assert_raise CompileError, fn -> Parser.parse!(path, File.read!(path)) end
      assert error.line == 8
      assert error.description =~ "needs a reader"
    end

    test "changes the catalog's hash when its file changes" do
      path = fixture("diagram", "drawn.md")
      tmp = Path.join(System.tmp_dir!(), "ixway-diagram-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(tmp, "diagrams"))
      on_exit(fn -> File.rm_rf!(tmp) end)

      page = Path.join(tmp, "drawn.md")
      File.cp!(path, page)
      svg = Path.join([tmp, "diagrams", "flow.svg"])
      File.cp!(fixture("diagram", "diagrams/flow.svg"), svg)
      before = Parser.catalog!([page], [], &Diagram.read!/3).hash

      File.write!(svg, String.replace(File.read!(svg), "Request", "Asked"))
      refute Parser.catalog!([page], [], &Diagram.read!/3).hash == before
    end
  end

  describe "a ### with its own metadata" do
    test "overrides what it names and inherits the rest" do
      [prompt, explicit] = parse("catalog", "beta.md").sections

      assert explicit.keys == ["prompt_cache.openai_explicit_enabled"]
      assert explicit.access == nil
      assert explicit.summary == prompt.summary
      assert explicit.keywords == prompt.keywords

      assert explicit.text ==
               "### Explicit writes {#explicit-writes}\n\nExplicit cache writes on Responses traffic."
    end
  end

  describe "catalog!/2" do
    test "orders pages by the given order, then by slug" do
      paths = Enum.map(~w(alpha.md beta.md glossary.md), &fixture("catalog", &1))
      catalog = Parser.catalog!(paths, ~w(glossary beta))

      assert Enum.map(catalog.pages, & &1.slug) == ~w(glossary beta alpha)

      assert Enum.map(catalog.sections, & &1.id) ==
               ~w(glossary#routing-terms beta#prompt-cache beta#explicit-writes alpha#locked-defaults alpha#dangling alpha#modes)
    end

    test "refuses two pages with one slug" do
      path = fixture("catalog", "alpha.md")

      assert_raise CompileError, ~r/two pages named `alpha`/, fn ->
        Parser.catalog!([path, path], [])
      end
    end
  end
end
