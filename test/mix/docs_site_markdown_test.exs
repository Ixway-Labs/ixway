defmodule IxwayDocs.MarkdownTest do
  @moduledoc """
  The ExDoc markdown processor (`docs/site/markdown.exs`): it renders the
  configuration guide's own constructs the way the app does, leaves code
  untouched, and sends links to unpublished repository files to GitHub.
  """

  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  Code.require_file("docs/site/markdown.exs", File.cwd!())

  defp html(markdown, opts) do
    markdown
    |> IxwayDocs.Markdown.to_ast(opts)
    |> ExDoc.DocAST.to_html()
    |> IO.iodata_to_binary()
  end

  defp page(dir, markdown) do
    File.mkdir_p!(Path.join(dir, "diagrams"))

    File.write!(
      Path.join(dir, "diagrams/flow.svg"),
      ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 320 90">\n) <>
        ~s(  <!-- a note -->\n  <rect class="d-box" x="0" y="0" width="10" height="10"/>\n</svg>\n)
    )

    path = Path.join(dir, "page.md")
    File.write!(path, markdown)
    path
  end

  test "a diagram line becomes the page's SVG at its natural width", %{tmp_dir: dir} do
    file = page(dir, ~s(Intro.\n\n{: diagram="flow" alt="How a request flows"}\n\nAfter.\n))
    out = html(File.read!(file), file: file)

    assert out =~ ~s(<figure class="ix-diagram" role="img" aria-label="How a request flows">)
    assert out =~ ~s(<svg width="320")
    assert out =~ ~s(class="d-box")
    refute out =~ "diagram="
    refute out =~ "a note"
  end

  test "standalone markers are dropped and their body kept", %{tmp_dir: dir} do
    file = page(dir, "Before.\n\n:::standalone\nOnly for **you**.\n:::\n\nAfter.\n")
    out = html(File.read!(file), file: file)

    assert out =~ "<strong>you</strong>"
    refute out =~ ":::"
  end

  test "fenced code is left exactly as written", %{tmp_dir: dir} do
    source =
      "```markdown\n:::standalone\n{: diagram=\"flow\" alt=\"x\"}\n[r](roadmap.md)\n:::\n```\n"

    file = page(dir, source)
    out = html(source, file: file, published: MapSet.new())

    assert out =~ ":::standalone"
    assert out =~ "diagram="
    refute out =~ "<figure"
    refute out =~ "github.com"
  end

  test "review notes are dropped from prose but not from inline code", %{tmp_dir: dir} do
    file = page(dir, "")

    out =
      html("Claim. <!-- review: check this -->\n\nWrite `<!-- review: why -->`.\n", file: file)

    refute out =~ "check this"
    assert out =~ "review: why"
  end

  describe "with a published set" do
    test "a link to an unpublished repository file goes to GitHub" do
      out =
        html("See the [roadmap](roadmap.md#open).\n",
          file: "docs/api.md",
          published: MapSet.new(["docs/api.md"])
        )

      assert out =~ ~s(href="https://github.com/Ixway-Labs/ixway/blob/main/docs/roadmap.md#open")
    end

    test "a link to a published page, or to no file, is left for ExDoc" do
      published = MapSet.new(["docs/api.md", "docs/roadmap.md"])

      assert html("[r](roadmap.md)\n", file: "docs/api.md", published: published) =~
               ~s(href="roadmap.md")

      assert html("[x](no-such-page.md)\n", file: "docs/api.md", published: published) =~
               ~s(href="no-such-page.md")
    end

    test "without one, links are untouched" do
      assert html("[r](roadmap.md)\n", file: "docs/api.md") =~ ~s(href="roadmap.md")
    end
  end
end
