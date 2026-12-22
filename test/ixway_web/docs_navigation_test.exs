defmodule IxwayWeb.DocsNavigationTest do
  @moduledoc """
  Every navigation path the docs and the app's own copy quote resolves to
  the navigation the app draws, so renaming a page, area or tab fails here
  until each place that quotes the old name follows.

  A source scan with `File.read!` and `Regex`, over `README.md`,
  `CONTRIBUTING.md`, `SECURITY.md`, the guides under `docs/`, the SDK
  READMEs and skills, and the code under `lib/`. `docs/adr/` and the
  changelogs are left out: they record past decisions in the names of their
  day.

  The navigation is read from `IxwayWeb.Layouts.nav_spaces/0` (Personal,
  Organization, Gateway), `IxwayWeb.Configure.areas/0` (Settings, and the
  Gateway areas' tabs) and `IxwayWeb.Configure.TabNav.workspace_tabs/1`.

  A path starts at a space or at Settings, may name the sidebar heading,
  then names an entry or a page in its group, then optionally a tab:
  `Settings › Access › Credentials`, `Organization › Observe › Agents ›
  Skills`, `Gateway › Providers`. Case is ignored. A path written with `›`
  is checked to its tab; after it, `→` names an action on the page
  (`… › Credentials → Mint a key`), and anything past the tab is a section
  of the page. A path written with `→` throughout is checked to its entry,
  because its last step is as often a button as a tab. An entry that has
  tabs is checked without its space too (`Model Pricing › Prices`). A
  segment filled in at run time (`"Settings › " <> label`) is skipped.

  What the scan cannot see: a page named outside a path (`**Keys &
  connections**` alone), a path into an entry without tabs past its entry,
  and a column or tile label. The column labels the docs quote are pinned in
  the last test, each read from the code that renders it.

  Where a quote is not a path into this app, or names where something used to
  be, the exception is an explicit entry below with its reason, and an entry
  that no longer matches anything fails, so the list only shrinks.
  """

  use ExUnit.Case, async: true

  alias IxwayWeb.Configure
  alias IxwayWeb.Configure.TabNav
  alias IxwayWeb.Layouts

  @root Path.expand("../..", __DIR__)

  @sources ~w(
    README.md CONTRIBUTING.md SECURITY.md
    docs/**/*.md
    sdk/*.md sdk/*/README.md sdk/connect/**/SKILL.md
    lib/**/*.ex lib/**/*.heex
  )
  @skipped ~w(docs/adr/)
  @separator_marks ["›", "→", "&rsaquo;", "&rarr;"]

  # `{file, start of the quote, why it is not checked}`.
  @exceptions [
    {"docs/configure/routing-policy.md", "Organization → Project",
     "the levels a routing default is set at, not a path"},
    {"lib/ixway_web/live/configure/routing_policy_tab.ex", "Organization → Project",
     "the levels a routing default is set at, not a path"},
    {"sdk/connect/README.md", "Settings → Models", "Cursor's own settings, not Ixway's"},
    {"lib/ixway_web/live/configure/access_credentials.ex", "Instance › Sign-in & credentials",
     "names the tab the credentials moved from"},
    {"lib/ixway_web/live/configure/access_signin.ex", "Instance › Sign-in",
     "names the tab sign-in policy moved from"},
    {"lib/ixway_web/live/inference_debt_live.ex", "Efficiency › Repetition",
     "names the tab the Repeats method replaced"}
  ]

  # A segment filled in at run time, or a placeholder.
  @dynamic ~r/^(?:"|#\{|<%|\{|<[a-z]|…|\.\.\.)/u

  @separator ~r/^ ?(›|→) ?/u

  test "every quoted navigation path names a page, area and tab that exist" do
    navigation = navigation()

    found =
      for {path, first, text, starts} <- sources(),
          {at, quoted, reason} <- check(text, navigation),
          do: {path, first + Enum.count(starts, &(&1 <= at)) - 1, quoted, reason}

    {excepted, failures} = Enum.split_with(found, &excepted?/1)

    assert failures == [], """
    #{length(failures)} quoted navigation path(s) no longer match the app's navigation.
    Quote what the app now draws, or fix the label in the code:

    #{Enum.map_join(failures, "\n", &failure/1)}
    """

    stale =
      Enum.reject(@exceptions, fn exception -> Enum.any?(excepted, &matches?(&1, exception)) end)

    assert stale == [], "These exceptions match nothing any more; remove them: #{inspect(stale)}"
  end

  test "the scan reads each way a path is written" do
    navigation = navigation()

    run = fn line ->
      line |> normalize_line(false) |> check(navigation) |> Enum.map(&elem(&1, 2))
    end

    assert run.("Open **Settings › Access › Credentials → Mint a key**.") == []
    assert run.("Open Settings → Intelligence → Features and choose.") == []
    assert run.("on [Personal › Keys & connections](get-a-key.md).") == []
    assert run.("Open **Organization › Observe › Agents › Skills**.") == []
    assert run.("watch them on **Gateway › Providers**") == []
    assert run.("as **Model Pricing › Prices** shows, under Access › Audit log") == []
    assert run.(~S|"Settings › " <> area.label|) == []

    assert [unknown_area] = run.("Open Settings › Operations › Rebuild rollups.")
    assert unknown_area =~ ~s|no Settings entry "Operations|
    assert unknown_area =~ ~s|"Instance"|

    assert [unknown_tab] = run.("in **Model Pricing › Overrides**")
    assert unknown_tab =~ ~s|Model Pricing has no tab "Overrides"|
    assert unknown_tab =~ ~s|"Prices"|

    assert [wrong_space] = run.("In Settings › Providers & Models, add one.")
    assert wrong_space =~ ~s|no Settings entry "Providers & Models"|
  end

  test "the column labels the docs quote are the ones the pages draw" do
    quoted = [
      {"docs/metrics.md", IxwayWeb.SkillsLive.estimated_spend_label()},
      {"docs/site/agents/skills.md", IxwayWeb.SkillsLive.estimated_spend_label()}
    ]

    for {doc, label} <- quoted do
      assert File.read!(Path.join(@root, doc)) =~ label,
             "#{doc} no longer quotes the column the page draws: #{inspect(label)}"
    end
  end

  defp failure({path, line, quoted, reason}), do: "#{path}:#{line}: #{inspect(quoted)}: #{reason}"

  # -- navigation ------------------------------------------------------------

  # For each place a path may start, its entries and each entry's tabs
  # (`roots`); the entries with tabs, which may be quoted alone (`tabbed`);
  # and the pattern that finds each kind of path.
  defp navigation do
    spaces = Map.new(Layouts.nav_spaces(), &{&1.label, entries(&1)})
    areas = Configure.areas()
    settings = for area <- Configure.sidebar_areas(), into: %{}, do: {area.label, tabs(area)}
    gateway = for area <- areas, area[:space] == :gateway, into: %{}, do: {area.label, tabs(area)}
    units = for tab <- Configure.area("organization").tabs, into: %{}, do: {tab.label, []}

    # `Organization › Units` reads as Settings' Organization area, whose
    # tabs share the space's name.
    roots =
      spaces
      |> Map.put("Settings", settings)
      |> Map.update!("Gateway", &merge(&1, gateway))
      |> Map.update!("Organization", &merge(&1, units))

    tabbed =
      for {_root, entries} <- roots,
          {label, [_ | _] = tabs} <- entries,
          not Map.has_key?(roots, label),
          not String.contains?(label, ["›", "→"]),
          reduce: %{} do
        acc -> merge(acc, %{label => tabs})
      end

    %{
      roots: roots,
      tabbed: tabbed,
      root_pattern: pattern(roots, "›|→"),
      tab_pattern: pattern(tabbed, "›")
    }
  end

  # An entry, the entry under its sidebar heading (`Observe › Agents`), and
  # each page of a group, which the navigation reaches as a page of its own.
  defp entries(space) do
    for heading <- space.headings,
        entry <- heading.entries,
        tabs = Enum.map(entry.tabs, & &1.label),
        {label, entry_tabs} <-
          [{entry.label, tabs} | headed(heading.title, entry.label, tabs)] ++
            Enum.map(tabs, &{&1, []}),
        reduce: %{} do
      acc -> merge(acc, %{label => entry_tabs})
    end
  end

  defp headed(nil, _label, _tabs), do: []

  defp headed(heading, label, tabs),
    do: [{heading, []}, {heading <> " › " <> label, tabs}, {heading <> " → " <> label, tabs}]

  defp tabs(area) do
    pages = area.tabs ++ Map.get(area, :details, []) ++ TabNav.workspace_tabs(area.slug)
    Enum.map(pages, & &1.label)
  end

  defp merge(left, right), do: Map.merge(left, right, fn _label, a, b -> Enum.uniq(a ++ b) end)

  # -- checking --------------------------------------------------------------

  # `{byte offset, quote, reason}` for each path in `text` that does not
  # resolve.
  defp check(text, %{roots: roots, tabbed: tabbed} = navigation) do
    root_paths =
      for [{at, len}, root, sep] <- Regex.scan(navigation.root_pattern, text, return: :index),
          {quoted, reason} <-
            check_root(part(text, root), part(text, sep), after_match(text, at, len), roots),
          do: {at, quoted, reason}

    tabbed_paths =
      for [{at, len}, label, _sep] <- Regex.scan(navigation.tab_pattern, text, return: :index),
          label = part(text, label),
          tabs = Map.fetch!(tabbed, label),
          {quoted, reason} <- check_tabs(label <> " ›", label, after_match(text, at, len), tabs),
          do: {at, quoted, reason}

    Enum.sort(root_paths ++ tabbed_paths)
  end

  defp check_root(root, sep, rest, roots) do
    entries = Map.fetch!(roots, root)

    case segment(rest, Map.keys(entries)) do
      :dynamic ->
        []

      :error ->
        [
          {"#{root} #{sep} #{words(rest)}",
           "no #{root} entry #{inspect(words(rest))}; #{root} has #{list(Map.keys(entries))}"}
        ]

      {:ok, entry, after_entry} ->
        with "›" <- sep,
             [matched, "›"] <- Regex.run(@separator, after_entry) do
          tail =
            binary_part(
              after_entry,
              byte_size(matched),
              byte_size(after_entry) - byte_size(matched)
            )

          check_tabs("#{root} › #{entry} ›", entry, tail, Map.fetch!(entries, entry))
        else
          _ -> []
        end
    end
  end

  defp check_tabs(_quoted, _entry, _rest, []), do: []

  defp check_tabs(quoted, entry, rest, tabs) do
    case segment(rest, tabs) do
      :error ->
        [
          {"#{quoted} #{words(rest)}",
           "#{entry} has no tab #{inspect(words(rest))}; it has #{list(tabs)}"}
        ]

      _resolved_or_dynamic ->
        []
    end
  end

  # The longest label `text` starts with as a whole word, ignoring case.
  defp segment(text, labels) do
    if Regex.match?(@dynamic, text) do
      :dynamic
    else
      labels
      |> Enum.sort_by(&byte_size/1, :desc)
      |> Enum.find_value(:error, &starts_with_label(text, &1))
    end
  end

  defp starts_with_label(text, label) do
    size = byte_size(label)

    with <<head::binary-size(^size), rest::binary>> <- text,
         true <- String.downcase(head) == String.downcase(label),
         false <- Regex.match?(~r/^[\p{L}\p{N}]/u, rest) do
      {:ok, label, rest}
    else
      _ -> nil
    end
  end

  # A label followed by a separator, unless it is itself a later step of a
  # path.
  defp pattern(labels, separators) do
    alternation =
      labels
      |> Map.keys()
      |> Enum.sort_by(&byte_size/1, :desc)
      |> Enum.map_join("|", &Regex.escape/1)

    Regex.compile!("(?<![\\p{L}\\p{N}&])(?<!› )(?<!→ )(#{alternation}) ?(#{separators}) ?", "u")
  end

  defp part(text, {at, len}), do: binary_part(text, at, len)

  defp after_match(text, at, len), do: binary_part(text, at + len, byte_size(text) - at - len)

  defp words(text),
    do:
      text
      |> String.split(~r/[.,;:()|]/u, parts: 2)
      |> hd()
      |> String.slice(0, 40)
      |> String.trim()

  defp list(labels), do: labels |> Enum.sort() |> Enum.map_join(", ", &inspect/1)

  defp excepted?(finding), do: Enum.any?(@exceptions, &matches?(finding, &1))

  defp matches?({path, _line, quoted, _reason}, {file, start, _why}),
    do: path == file and String.starts_with?(quoted, start)

  # -- sources ---------------------------------------------------------------

  # Each run of lines around a separator as one line of text: its lines
  # normalized and joined by a space so a path wrapped across lines reads
  # whole, with the number of its first line and the byte offset each of its
  # lines starts at. Only the lines within one of a separator are read: the
  # rest of a source holds no path, and normalizing all of `lib/` costs
  # seconds of CPU a shared CI runner does not have.
  defp sources do
    marks = :binary.compile_pattern(@separator_marks)

    for pattern <- @sources,
        file <- Path.wildcard(Path.join(@root, pattern)),
        path = Path.relative_to(file, @root),
        not Enum.any?(@skipped, &String.starts_with?(path, &1)),
        content = File.read!(file),
        String.contains?(content, marks),
        {first, lines} <- runs(content, marks, String.ends_with?(path, [".ex", ".heex"])),
        uniq: true do
      starts = [0 | Enum.scan(lines, 0, &(&2 + byte_size(&1) + 1))]
      {path, first, Enum.join(lines, " "), Enum.drop(starts, -1)}
    end
  end

  # `{number of the first line, normalized lines}` for each run of
  # consecutive lines within one of a line holding a separator.
  defp runs(content, marks, code?) do
    lines = content |> String.split("\n") |> List.to_tuple()
    last = tuple_size(lines) - 1

    near =
      for index <- 0..last//1,
          String.contains?(elem(lines, index), marks),
          near <- max(index - 1, 0)..min(index + 1, last)//1,
          uniq: true,
          do: near

    near
    |> Enum.sort()
    |> Enum.with_index()
    |> Enum.chunk_by(fn {index, position} -> index - position end)
    |> Enum.map(fn [{first, _} | _] = run ->
      {first + 1, Enum.map(run, fn {index, _} -> normalize_line(elem(lines, index), code?) end)}
    end)
  end

  defp normalize_line(line, code?) do
    line
    |> String.trim()
    |> then(&if code?, do: unwrap_code(&1), else: &1)
    |> String.replace(~r/\[([^\]]*)\]\([^)]*\)/u, "\\1")
    |> String.replace(~r/<\/?(?:strong|b|em|code|span)[^>]*>/u, "")
    |> String.replace(["**", "`"], "")
    |> String.replace("&amp;", "&")
    |> String.replace("&rsaquo;", "›")
    |> String.replace("&rarr;", "→")
    |> String.split()
    |> Enum.join(" ")
  end

  # A comment's marker, and a string continued on the next line
  # (`"… Routing " <>` then `"policy …"`), so the words read on.
  defp unwrap_code(line) do
    line
    |> String.replace(~r/^#+ ?/u, "")
    |> String.replace(~r/" ?<>$/u, "")
    |> String.replace(~r/^"/u, "")
  end
end
