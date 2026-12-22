defmodule Ixway.DocsTest do
  @moduledoc """
  `Ixway.Docs` as a reader and Ask call it, against a fixture catalog, and the
  drift tests that hold the guide in `docs/configure/` to its rules:

    * every section id is unique, and every docs id the code names resolves;
    * every setting key belongs to exactly one section, and every key a
      section names is a setting;
    * every link between pages resolves to a page and a section;
    * every summary, section and `access` is within the authoring rules.

  The drift tests read the compiled catalog's `docs/configure` pages only; the
  test-only fixture root (`config/test.exs`) is not part of the guide.
  """

  use ExUnit.Case, async: true

  alias Ixway.Docs
  alias Ixway.Docs.Parser
  alias Ixway.Operator.Settings

  @fixtures Path.expand("../support/docs/catalog", __DIR__)
  @repo Path.expand("../..", __DIR__)
  @guide Path.join(@repo, "docs/configure")

  setup_all do
    paths = Enum.map(~w(alpha.md beta.md glossary.md), &Path.join(@fixtures, &1))
    %{catalog: Parser.catalog!(paths, ~w(alpha beta glossary))}
  end

  describe "reading" do
    test "pages and sections, in reading order", %{catalog: catalog} do
      assert Enum.map(Docs.pages(catalog), & &1.slug) == ~w(alpha beta glossary)
      assert Docs.page("beta", catalog).title == "Beta caching"
      assert Docs.page("missing", catalog) == nil

      assert Enum.map(Docs.sections(catalog), & &1.id) ==
               ~w(alpha#locked-defaults alpha#dangling alpha#modes beta#prompt-cache beta#explicit-writes glossary#routing-terms)
    end

    test "section/1 takes a ## or ### id", %{catalog: catalog} do
      assert Docs.section("alpha#locked-defaults", catalog).title == "Locked defaults"
      assert Docs.section("alpha#dangling", catalog).parent == "alpha#locked-defaults"
      assert Docs.section("alpha#nope", catalog) == nil
      assert Docs.section("alpha", catalog) == nil
      assert Docs.section("beta#locked-defaults", catalog) == nil
    end

    test "for_key/1 finds the section whose metadata lists the key", %{catalog: catalog} do
      assert Docs.for_key("ask.mode", catalog).id == "alpha#locked-defaults"
      assert Docs.for_key("prompt_cache.enabled", catalog).id == "beta#prompt-cache"

      assert Docs.for_key("prompt_cache.openai_explicit_enabled", catalog).id ==
               "beta#explicit-writes"

      assert Docs.for_key("query.row_cap", catalog) == nil
    end

    test "for_area/2 reads the area map, falling back from a tab to its area" do
      catalog = %{
        pages: [],
        sections: [section("routing-policy#a"), section("routing-profiles#b")],
        hash: ""
      }

      assert Enum.map(Docs.for_area("routing", "policy", catalog), & &1.id) == [
               "routing-policy#a"
             ]

      assert Enum.map(Docs.for_area("routing", "unlisted", catalog), & &1.id) ==
               ["routing-profiles#b", "routing-policy#a"]

      assert Docs.for_area("nowhere", nil, catalog) == []
    end

    test "search/1 ranks keys, then keywords and titles, then summaries", %{catalog: catalog} do
      assert [%{id: "beta#prompt-cache"} | _] = Docs.search("prompt_cache.enabled", catalog)
      assert [%{id: "alpha#modes"} | _] = Docs.search("What does shadow mode do?", catalog)

      assert [%{id: "beta#prompt-cache"}, %{id: "beta#explicit-writes"}] =
               Docs.search("caching", catalog)

      assert Docs.search("the and of", catalog) == []
      assert Docs.search("zebra", catalog) == []
    end

    test "search/1 is deterministic: ties keep reading order", %{catalog: catalog} do
      # Equal scores, with ids deliberately opposed to lexical order. An
      # empty result or an alphabetical sort must fail this contract.
      sections =
        for id <- ~w(beta#prompt-cache alpha#locked-defaults) do
          catalog
          |> then(&Docs.section(id, &1))
          |> Map.merge(%{keys: [], keywords: ["shared"], title: "Tie", summary: ""})
        end

      assert Docs.search("shared", %{catalog | sections: sections}) == sections

      reversed = Enum.reverse(sections)
      assert Docs.search("shared", %{catalog | sections: reversed}) == reversed
    end

    test "glossary/0 is one entry per row", %{catalog: catalog} do
      assert [%{term: "Routing profile", code: "intent"}, %{term: "Shadow"}] =
               Docs.glossary(catalog)
    end

    test "url/1 addresses a page or a section" do
      assert Docs.url("routing-policy") == "/docs/routing-policy"
      assert Docs.url("routing-policy#locked-defaults") == "/docs/routing-policy#locked-defaults"
      assert Docs.url(%{id: "alpha#modes"}) == "/docs/alpha#modes"
    end

    test "version/0 is the app version and a content hash", %{catalog: catalog} do
      assert Docs.version(catalog) == "#{Application.spec(:ixway, :vsn)}+#{catalog.hash}"
      assert catalog.hash =~ ~r/\A[0-9a-f]{12}\z/
    end

    test "markdown/2 drops standalone blocks on a managed install", %{catalog: catalog} do
      section = Docs.section("alpha#modes", catalog)

      standalone = Docs.markdown(section, false)
      assert standalone =~ "On a standalone install the operator owns this."
      refute standalone =~ ":::"

      managed = Docs.markdown(section, true)
      refute managed =~ "standalone install"
      refute managed =~ ":::"
      assert managed =~ "Text after the block."
    end
  end

  defp section(id) do
    [page, anchor] = String.split(id, "#")
    %{id: id, page: page, anchor: anchor, subsections: [], keys: []}
  end

  ## Drift

  defp guide_pages, do: Enum.filter(Docs.pages(), &String.starts_with?(&1.file, @guide))
  defp guide_sections, do: Enum.flat_map(guide_pages(), & &1.sections)

  describe "drift: ids" do
    @describetag :docs_drift

    test "every section id is unique across the guide" do
      ids = Enum.map(guide_sections(), & &1.id)
      assert ids -- Enum.uniq(ids) == []
    end

    test "every docs id the code names resolves to a section or page" do
      unresolved =
        for path <- Path.wildcard(Path.join(@repo, "lib/**/*.{ex,heex}")),
            {target, line} <- docs_references(File.read!(path)),
            not resolves?(target),
            do: "#{Path.relative_to(path, @repo)}:#{line}: #{target}"

      assert unresolved == []
    end

    test "the reference scanner sees each way code names a section" do
      source = """
      doc: "routing-policy#locked-defaults",
      Docs.url("pricing")
      Ixway.Docs.section("access#roles")
      ~s(docs:optimization#prompt-cache)
      doc: nil
      """

      assert docs_references(source) == [
               {"routing-policy#locked-defaults", 1},
               {"pricing", 2},
               {"access#roles", 3},
               {"optimization#prompt-cache", 4}
             ]
    end

    test "the reference scanner keeps source order and lines across multiline calls" do
      source = """
      Docs.url("pricing"); doc: "access#roles"
      Ixway.Docs.section(
        "routing-policy#locked-defaults"
      )
      doc: nil
      Docs.url(variable)
      """

      assert docs_references(source) == [
               {"pricing", 1},
               {"access#roles", 1},
               {"routing-policy#locked-defaults", 3}
             ]
    end

    test "resolution rejects a missing page or an anchor belonging to another page" do
      assert resolves?("routing-policy")
      assert resolves?("routing-policy#locked-defaults")
      refute resolves?("no-such-guide")
      refute resolves?("no-such-guide#locked-defaults")
      refute resolves?("pricing#locked-defaults")
    end
  end

  # A section is named in code as a `doc:` field, an argument to
  # `Docs.url/1` or `Docs.section/1`, or a `docs:<id>` citation.
  @references ~r/
    \bdoc:\s*"([a-z0-9-]+(?:\#[a-z0-9-]+)?)"
    |Docs\.(?:url|section)\(\s*"([a-z0-9-]+(?:\#[a-z0-9-]+)?)"
    |\bdocs:([a-z0-9-]+\#[a-z0-9-]+)
  /x

  defp docs_references(source) do
    # Scan once per file, not three times per line of every source file.
    @references
    |> Regex.scan(source, return: :index, capture: :all_but_first)
    |> Enum.map(fn captures ->
      {offset, size} = Enum.find(captures, fn {offset, _size} -> offset >= 0 end)
      line = 1 + length(:binary.matches(binary_part(source, 0, offset), "\n"))
      {binary_part(source, offset, size), line}
    end)
  end

  defp resolves?(target) do
    case String.split(target, "#", parts: 2) do
      [slug] -> Docs.page(slug) != nil
      [_slug, _anchor] -> Docs.section(target) != nil
    end
  end

  describe "drift: setting keys" do
    @describetag :docs_drift

    test "every setting key belongs to exactly one section" do
      owners = guide_sections() |> Enum.flat_map(fn s -> Enum.map(s.keys, &{&1, s.id}) end)
      by_key = Enum.group_by(owners, &elem(&1, 0), &elem(&1, 1))

      unowned = Enum.reject(Settings.keys(), &Map.has_key?(by_key, &1))
      shared = for {key, [_, _ | _] = ids} <- by_key, do: "#{key}: #{Enum.join(ids, ", ")}"

      assert {unowned, shared} == {[], []},
             "unowned: #{Enum.join(unowned, " ")}\nin more than one section: #{Enum.join(shared, "; ")}"
    end

    test "every key a section names is a setting" do
      known = MapSet.new(Settings.keys())

      unknown =
        for section <- guide_sections(),
            key <- section.keys,
            key not in known,
            do: "#{section.id}: #{key}"

      assert unknown == []
    end
  end

  describe "drift: links" do
    @describetag :docs_drift

    test "every link between pages resolves to a page and a section" do
      broken =
        for page <- guide_pages(),
            {href, line} <- page.links,
            reason = broken_link(page, href),
            do: "#{Path.relative_to(page.file, @repo)}:#{line}: #{href} (#{reason})"

      assert broken == []
    end
  end

  # The forms the authoring rules allow: `page.md`, `page.md#id`, `#id`.
  defp broken_link(page, "#" <> anchor),
    do: if(anchor in page.anchors, do: nil, else: "no such section on this page")

  defp broken_link(_page, href) do
    case Regex.run(~r/\A([a-z0-9-]+)\.md(?:#([a-z0-9-]+))?\z/, href) do
      [_, slug] ->
        if Docs.page(slug), do: nil, else: "no such page"

      [_, slug, anchor] ->
        anchor_reason(Docs.page(slug), anchor)

      nil ->
        "not a relative link to a configuration page; cite pages by relative " <>
          "link, never ADRs"
    end
  end

  defp anchor_reason(nil, _anchor), do: "no such page"

  defp anchor_reason(page, anchor),
    do: if(anchor in page.anchors, do: nil, else: "no such section")

  describe "drift: authoring rules" do
    @describetag :docs_drift

    test "every summary is under 160 characters" do
      long = for s <- guide_sections(), String.length(s.summary) >= 160, do: s.id
      assert long == []
    end

    test "every section is at most 8 KB" do
      large =
        for s <- guide_sections(), byte_size(s.text) > 8192, do: "#{s.id}: #{byte_size(s.text)}"

      assert large == []
    end

    # A missing file or alt text fails the build (`Ixway.Docs.ParserTest`);
    # this is the other direction: no diagram is left behind by its page.
    test "every diagram file is drawn by a page" do
      drawn = guide_pages() |> Enum.flat_map(&Map.keys(&1.diagrams)) |> MapSet.new()

      orphans =
        for path <- Path.wildcard(Path.join([@guide, "diagrams", "*"])),
            not MapSet.member?(drawn, Path.basename(path, ".svg")),
            do: Path.relative_to(path, @repo)

      assert orphans == []
    end

    test "every routing-strategy page draws how a request flows through it" do
      pages = Enum.filter(guide_pages(), &String.starts_with?(&1.slug, "routing-strategy-"))
      assert length(pages) == 6

      for page <- pages do
        name = String.replace_prefix(page.slug, "routing-strategy-", "") <> "-flow"
        assert Map.has_key?(page.diagrams, name), page.slug
      end
    end

    # A section's `access` names the Configure action its subject needs. The
    # Access area has none of its own (accounts, keys, secrets each have their
    # action), so any action `Ixway.Access` knows is accepted.
    test "every access names an action" do
      actions = Ixway.Access.actions()

      wrong =
        for s <- guide_sections(), s.access, s.access not in actions, do: "#{s.id}: #{s.access}"

      assert wrong == []
    end
  end
end
