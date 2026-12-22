defmodule IxwayWeb.NavRegistryTest do
  @moduledoc """
  Every view the navigation reaches records its subject and its primary
  reader beside its entry (`docs/design-system.md`, "How each measure is
  shown"): one subject has one home, so two entries of a space never share a
  subject. Turns and Price approvals are declared views with no sidebar
  entry. The fields are metadata: nothing that admits,
  authorizes, routes or draws the sidebar reads them.
  """

  use ExUnit.Case, async: true

  alias IxwayWeb.Layouts

  @root Path.expand("../../..", __DIR__)

  @interrogative ~r/\A(?:who|what|where|why|how|which|when)\b/i

  defp sidebar_entries do
    for heading <-
          Enum.flat_map(Layouts.nav_spaces(), & &1.headings) ++ Layouts.configure_headings(),
        entry <- heading.entries,
        page <- [entry | entry.tabs],
        do: page
  end

  # The pages of one space (an entry, or each tab of a group), once each.
  defp space_pages(headings) do
    for(heading <- headings, entry <- heading.entries, page <- pages(entry), do: page)
    |> Enum.uniq_by(& &1.id)
  end

  defp pages(%{tabs: []} = entry), do: [entry]
  defp pages(%{tabs: tabs}), do: tabs

  test "every entry, tab and off-nav page names a subject and a known reader" do
    all = Layouts.nav_pages() ++ sidebar_entries()
    assert length(all) > 30, "the registry yielded almost nothing — did nav_pages/0 move?"

    missing =
      for page <- all,
          not (is_binary(page[:subject]) and String.trim(page[:subject]) != "") or
            page[:reader] not in Layouts.readers(),
          uniq: true,
          do: {page.id, page[:subject], page[:reader]}

    assert missing == [], """
    These entries lack a subject (a short noun phrase: what the view is about) or a reader
    (one of #{inspect(Layouts.readers())}). Pass `subject:` and `reader:` to `page/5` in
    `IxwayWeb.Layouts`, or set them on the area in `IxwayWeb.Configure`:
    #{inspect(missing, pretty: true)}
    """
  end

  test "a subject is a noun phrase, not a question" do
    questions =
      for page <- Layouts.nav_pages(),
          Regex.match?(@interrogative, page.subject) or String.ends_with?(page.subject, "?"),
          do: {page.id, page.subject}

    assert questions == [], "name the subject instead of asking it: #{inspect(questions)}"
  end

  test "entry and tab labels are nouns, not questions" do
    labels =
      Enum.map(Layouts.nav_pages() ++ sidebar_entries(), & &1.label) ++
        for area <- IxwayWeb.Configure.areas(), tab <- area.tabs, do: tab.label

    questions =
      for label <- Enum.uniq(labels),
          Regex.match?(@interrogative, label) or String.ends_with?(label, "?"),
          do: label

    assert questions == [], "name the page or tab instead of asking: #{inspect(questions)}"
  end

  test "subjects are unique within a space, and within Settings" do
    for {name, headings} <-
          Enum.map(Layouts.nav_spaces(), &{&1.id, &1.headings}) ++
            [configure: Layouts.configure_headings()] do
      dupes =
        headings
        |> space_pages()
        |> Enum.group_by(&String.downcase(&1.subject), & &1.id)
        |> Enum.filter(fn {_subject, ids} -> length(ids) > 1 end)

      assert dupes == [], """
      #{name}: two views share a subject, so the subject has two homes. Consolidate them, or
      make one a pointer (a link or drill) to the other: #{inspect(dupes)}
      """
    end
  end

  test "Turns and Price approvals are declared views with no sidebar entry" do
    off = Map.new(Layouts.off_nav(), &{&1.id, &1})

    assert %{path: "/turns", reader: :lead} = off[:turns]
    assert %{path: "/billing", reader: :finance} = off[:billing]

    on_sidebar = MapSet.new(sidebar_entries(), & &1.id)

    stray = for id <- Map.keys(off), MapSet.member?(on_sidebar, id), do: id
    assert stray == [], "off-nav pages drawn in the sidebar: #{inspect(stray)}"

    # Reached from their owners, which stay lit for them.
    assert Layouts.entry_lighting(:turns) == :sessions
    assert Layouts.entry_lighting(:billing) == :cfg_pricing
  end

  test "subject and reader are metadata: nothing that admits, routes or draws reads them" do
    for rel <- ~w(
          lib/ixway_web/access_policy.ex
          lib/ixway_web/access_policy/interactions.ex
          lib/ixway_web/router.ex
          lib/ixway_web/drill.ex
          lib/ixway_web/filters.ex
          lib/ixway_web/commands.ex
          lib/ixway_web/saved_views.ex
        ) do
      source = File.read!(Path.join(@root, rel))

      refute source =~ ~r/\.(?:subject|reader)\b(?![_(?!])/,
             "#{rel} reads a nav entry's subject or reader; they are metadata only"
    end

    # The sidebar draws labels, icons and paths, never the metadata.
    for rel <-
          ~w(lib/ixway_web/components/layouts.ex lib/ixway_web/components/layouts/navigation.ex) do
      layouts = File.read!(Path.join(@root, rel))
      refute layouts =~ ~r/\b(?:entry|page|tab)\.(?:subject|reader)\b/
    end
  end
end
