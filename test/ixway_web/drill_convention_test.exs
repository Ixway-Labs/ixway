defmodule IxwayWeb.DrillConventionTest do
  @moduledoc """
  Every table and stat tile on the dashboard drills, or says why not
  (ADR-0064).

  A source scan rather than a render test: rendering every view needs a
  fixture per view and still misses a table behind an empty state. For
  each `<table` and `<.stat` under `lib/ixway_web/live/**` and
  `lib/ixway_web/components/`, the element passes when its source carries
  a drill affordance (`navigate=`, `patch=`, `href=`, `<.drill`,
  `JS.navigate(`, `Drill.to(`), or when the HEEx comment immediately above
  it states a reason:

      <%!-- drill: none — identity table; no row entity --%>

  A run of `<.stat>` tiles with nothing between them is one group, and a
  comment above the first covers the run — a grid of one entity's figures
  is one decision, not eight.

  Everything else is *pending*: a burn-down list, committed below, that
  may only shrink. An inert element not on the list fails — a new table
  without a drill is a reviewed decision, not a default — and a listed
  element that has since gained one fails too, so the list stays honest.
  A `<%!-- drill: pending --%>` comment above a listed element is
  welcome documentation; the list is the contract.

  What the scan cannot see is whether the affordance sits on the *right*
  cell or names the *right* target; the per-page tests are for that.
  """

  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  @files Enum.sort(
           Path.wildcard(Path.join(@root, "lib/ixway_web/live/**/*.ex")) ++
             Path.wildcard(Path.join(@root, "lib/ixway_web/components/*.ex"))
         )

  @affordances ~w(navigate= patch= href= <.drill JS.navigate\( Drill.to\()

  # The burn-down list, as `file#id`. Each entry is an inventoried element
  # whose drill target does not exist yet (a `/turns` index, a dimension a
  # page cannot parse) — never a permanent exception, which is what
  # `drill: none` is for. Remove an entry when its drill lands; never add
  # one without saying what it waits on. Empty now: every inventoried
  # element drills or says why not.
  @pending []

  test "every table and stat tile drills, or says why not" do
    elements = Enum.flat_map(@files, &scan/1)

    assert elements != [], "the scan found nothing — did the templates move?"

    {pending, malformed} =
      Enum.reduce(elements, {[], []}, fn element, {pending, malformed} ->
        cond do
          element.drills? -> {pending, malformed}
          element.note == :none -> {pending, malformed}
          element.note == :malformed -> {pending, [element | malformed]}
          true -> {[element | pending], malformed}
        end
      end)

    assert malformed == [],
           "a `drill:` comment without a reason: " <>
             Enum.map_join(malformed, ", ", &"#{&1.file}:#{&1.line}") <>
             " — write `drill: none — <reason>` or `drill: pending`"

    found = MapSet.new(pending, & &1.key)
    listed = MapSet.new(@pending)

    new = MapSet.difference(found, listed)
    stale = MapSet.difference(listed, found)

    assert {MapSet.size(new), MapSet.size(stale)} == {0, 0},
           "inert without a stated reason (give it a drill, a `drill: none — reason` " <>
             "comment, or — for a target that does not exist yet — an entry in @pending):\n  " <>
             Enum.join(Enum.sort(new), "\n  ") <>
             "\nlisted as pending but no longer inert — take these off @pending:\n  " <>
             Enum.join(Enum.sort(stale), "\n  ")

    # The burn-down count, stated so a diff that grows it is a reviewed one.
    assert @pending == []
  end

  # A row that drills is clickable as a whole through its `data-row-link`
  # link (`assets/js/row_links.js`), never a `phx-click={JS.navigate(…)}` on
  # the `<tr>`: that raced with the links inside it, and a click on one fired
  # both navigations.
  test "no table row navigates through a phx-click on the <tr>" do
    offenders =
      for path <- Path.wildcard(Path.join(@root, "lib/ixway_web/**/*.ex")),
          rel = Path.relative_to(path, @root),
          source = File.read!(path),
          [{start, _len}] <- Regex.scan(~r/<tr\b/, source, return: :index),
          {open, _close} = opening_tag(source, start),
          String.contains?(open, "phx-click={JS.navigate"),
          do: "#{rel}:#{line_of(source, start)}"

    assert offenders == [],
           "a `<tr>` navigates through phx-click; mark the row's primary link " <>
             "`data-row-link` instead (a `<.drill>` already is):\n  " <>
             Enum.join(offenders, "\n  ")
  end

  # An entity page opens in the space of the page it was drilled from and
  # lights that page's entry (ADR-0216), so a drill to one names its origin.
  # A literal context without `:via` is refused; a context the call site
  # computes (an entity page passing its own `@via` on) is trusted.
  @entities ~w(session request output application run issue finding)a

  test "every drill to an entity page names its origin" do
    offenders =
      for path <- Path.wildcard(Path.join(@root, "lib/ixway_web/**/*.ex")),
          rel = Path.relative_to(path, @root),
          {line, target} <- entity_drills(File.read!(path)),
          do: "#{rel}:#{line} (#{target})"

    assert offenders == [],
           "a drill to an entity page without `via:`; pass the page's own nav id, " <>
             "or `@via` on an entity page so a chain keeps its space:\n  " <>
             Enum.join(offenders, "\n  ")
  end

  # Templates are strings to the parser, so each `Drill.to(` call is cut
  # out of the source text and parsed on its own.
  # O8: an entity page's address is spelled in `IxwayWeb.Drill`, which is
  # also what carries the origin. A hand-built path drops it, and the page
  # it opens falls back to a space the reader was not in. A page's own
  # address may be built in place when the line above says so.
  @entity_path ~r{~p"/(sessions|requests|outputs|efficiency)/#\{|~p"/applications/#\{|/efficiency\?issue=}

  test "no entity page is linked by a hand-built path" do
    offenders =
      for path <- Path.wildcard(Path.join(@root, "lib/ixway_web/**/*.ex")),
          rel = Path.relative_to(path, @root),
          rel != "lib/ixway_web/drill.ex",
          lines = path |> File.read!() |> String.split("\n"),
          {line, index} <- Enum.with_index(lines),
          Regex.match?(@entity_path, line),
          not (index > 0 and String.contains?(Enum.at(lines, index - 1), "drill: own address")),
          do: "#{rel}:#{index + 1}"

    assert offenders == [],
           "an entity page linked by a hand-built path; use `IxwayWeb.Drill.to/2` " <>
             "with `via:`:\n  " <> Enum.join(offenders, "\n  ")
  end

  defp entity_drills(source) do
    for [{at, len}] <- Regex.scan(~r/\bDrill\.to\(/, source, return: :index),
        call = binary_part(source, at, call_length(source, at + len, 1) + len),
        {:ok, {_to, _meta, [target | ctx]}} <- [Code.string_to_quoted(call)],
        entity(target) in @entities and not via?(ctx),
        do: {line_of(source, at), entity(target)}
  end

  # The length of a call's arguments up to its closing parenthesis.
  defp call_length(source, from, depth, offset \\ 0)
  defp call_length(_source, _from, 0, offset), do: offset

  defp call_length(source, from, depth, offset) do
    case binary_part(source, from + offset, 1) do
      "(" -> call_length(source, from, depth + 1, offset + 1)
      ")" -> call_length(source, from, depth - 1, offset + 1)
      _ -> call_length(source, from, depth, offset + 1)
    end
  end

  defp entity({kind, _id}) when is_atom(kind), do: kind
  defp entity({:{}, _, [kind | _]}) when is_atom(kind), do: kind
  defp entity(_other), do: nil

  defp via?([]), do: false
  defp via?([{:%{}, _, pairs}]), do: Keyword.has_key?(pairs, :via)
  defp via?([_computed]), do: true

  ## The scan

  defp scan(path) do
    source = File.read!(path)
    rel = Path.relative_to(path, @root)

    tables =
      for [{start, _len}] <- Regex.scan(~r/<table\b/, source, return: :index) do
        {open, close} = opening_tag(source, start)
        region_end = region_end(source, close, "</table>")
        element(source, rel, start, open, binary_part(source, start, region_end - start), "")
      end

    stats =
      for [{start, _len}] <- Regex.scan(~r/<\.stat\b/, source, return: :index) do
        {open, close} = opening_tag(source, start)

        source
        |> element(rel, start, open, open, "stat:")
        |> Map.put(:region_end, region_end(source, close, "</.stat>"))
      end

    tables ++ inherit_notes(stats, source)
  end

  # A tile with no note of its own takes the previous tile's when nothing
  # but whitespace separates them.
  defp inherit_notes(stats, source) do
    stats
    |> Enum.reduce({[], nil}, fn stat, {acc, prev} ->
      stat =
        if (is_nil(stat.note) and prev) && blank_between?(source, prev.region_end, stat.start) do
          %{stat | note: prev.note}
        else
          stat
        end

      {[stat | acc], stat}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp blank_between?(source, from, to) when to >= from,
    do: source |> binary_part(from, to - from) |> String.trim() == ""

  defp blank_between?(_source, _from, _to), do: false

  defp element(source, rel, start, open, region, prefix) do
    key = attribute(open, "id") || attribute(open, "label") || "L#{line_of(source, start)}"

    %{
      file: rel,
      key: "#{rel}##{prefix}#{key}",
      start: start,
      line: line_of(source, start),
      drills?: Enum.any?(@affordances, &String.contains?(region, &1)),
      note: note_above(source, start)
    }
  end

  # The opening tag, brace-aware: an attribute like `tone={if x > 0, …}`
  # holds a `>` the tag does not end at. Byte offsets throughout —
  # `Regex.scan/3` returns them, and a grapheme index drifts after the
  # first em dash in a file.
  defp opening_tag(source, start) do
    close = find_close(source, start, 0)
    {binary_part(source, start, close - start + 1), close}
  end

  defp find_close(source, at, _depth) when at >= byte_size(source), do: at - 1

  defp find_close(source, at, depth) do
    case :binary.at(source, at) do
      ?{ -> find_close(source, at + 1, depth + 1)
      ?} -> find_close(source, at + 1, depth - 1)
      ?> when depth == 0 -> at
      _other -> find_close(source, at + 1, depth)
    end
  end

  defp region_end(source, from, closing) do
    case :binary.match(source, closing, scope: {from, byte_size(source) - from}) do
      {at, len} -> at + len
      :nomatch -> byte_size(source)
    end
  end

  # `id="literal"`, `id={"prefix-#{x}"}` (interpolations become `*`) or
  # `id={expr}` (kept as written).
  defp attribute(open, name) do
    cond do
      match = Regex.run(~r/\s#{name}="([^"]*)"/, open) ->
        Enum.at(match, 1)

      match = Regex.run(~r/\s#{name}=\{"((?:[^"\\]|\\.)*)"\}/, open) ->
        match |> Enum.at(1) |> String.replace(~r/#\{[^}]*\}/, "*")

      match = Regex.run(~r/\s#{name}=\{([^}]*)\}/, open) ->
        "{" <> Enum.at(match, 1) <> "}"

      true ->
        nil
    end
  end

  # The HEEx comment immediately above the element — nothing but whitespace
  # between its end and the tag.
  defp note_above(source, start) do
    before = binary_part(source, 0, start)

    case Regex.run(~r/<%!--\s*drill:\s*((?:(?!--%>).)*?)\s*--%>\s*\z/s, before) do
      nil ->
        nil

      [_all, body] ->
        cond do
          Regex.match?(~r/\Anone\s+—\s+\S/, body) -> :none
          body == "pending" -> :pending
          true -> :malformed
        end
    end
  end

  defp line_of(source, at) do
    source |> binary_part(0, at) |> String.split("\n") |> length()
  end
end
