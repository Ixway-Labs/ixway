defmodule IxwayDocs.SiteTest do
  @moduledoc """
  The public site's build steps (`docs/site/site.exs`): review notes are kept
  out of the files ExDoc indexes for search, and the scan of a built site
  reports anything that must not ship.
  """

  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  Code.require_file("docs/site/site.exs", File.cwd!())

  alias IxwayDocs.Site

  describe "strip_review_notes/1" do
    test "drops notes from prose but keeps fenced code and inline code" do
      text = """
      Before. <!-- review: check this -->
      <!-- review: screenshot: a page -->
      Quoted `<!-- review: what to check -->` stays.

      ```
      <!-- review: example in code -->
      ```
      """

      stripped = Site.strip_review_notes(text)

      refute stripped =~ "check this"
      refute stripped =~ "screenshot"
      assert stripped =~ "Before."
      assert stripped =~ "`<!-- review: what to check -->`"
      assert stripped =~ "```\n<!-- review: example in code -->\n```"
    end
  end

  describe "without_review_notes/3" do
    test "reads a page with notes from a copy, kept in its original group",
         %{tmp_dir: dir} do
      noted = Path.join(dir, "docs/site/use/noted.md")
      plain = Path.join(dir, "docs/site/use/plain.md")
      File.mkdir_p!(Path.dirname(noted))
      File.write!(noted, "# Noted\n\nText.\n<!-- review: owner decision -->\n")
      File.write!(plain, "# Plain\n\nText.\n")
      copies = Path.join(dir, "copies")
      use_group = Regex.compile!("^" <> Regex.escape(Path.join(dir, "docs/site/use/")))
      start_group = ~r/never/
      groups = [Start: start_group, Use: use_group]

      {extras, new_groups} =
        Site.without_review_notes([{noted, [title: "Noted"]}, plain], groups, copies)

      copy = Path.join(copies, noted)
      assert [{^copy, opts}, ^plain] = extras
      assert opts[:source] == noted
      assert opts[:title] == "Noted"
      refute File.read!(copy) =~ "review:"
      assert File.read!(noted) =~ "review:"
      assert new_groups[:Use] == [use_group, copy]
      assert new_groups[:Start] == [start_group]
    end
  end

  describe "findings/2" do
    test "reports review notes, internal tasks and development commands", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "dist"))
      File.write!(Path.join(dir, "clean.html"), "<p>Run mix ixway.audit and mix testing.</p>")
      File.write!(Path.join(dir, "page.html"), "<p>Run <code>mix bench.overhead</code>.</p>")

      File.write!(
        Path.join(dir, "dist/search_data-ABC.js"),
        ~s(searchData={"items":[{"doc":"Text <!-- review: note --> MIX_ENV=test mix test.live"}]})
      )

      found = Site.findings(dir, ["bench.overhead", "ixway.intel"])

      assert {"page.html", "internal task bench.overhead"} in found
      assert {"dist/search_data-ABC.js", "review note"} in found
      assert {"dist/search_data-ABC.js", "MIX_ENV=test command"} in found
      assert {"dist/search_data-ABC.js", "`mix test` command"} in found
      refute Enum.any?(found, fn {file, _} -> file == "clean.html" end)
    end

    test "a near-miss task name is not an internal task", %{tmp_dir: dir} do
      File.write!(
        Path.join(dir, "page.html"),
        "<p>ixway.intelligence and docs.ixway.intel.com</p>"
      )

      assert Site.findings(dir, ["ixway.intel"]) == []
    end
  end
end
