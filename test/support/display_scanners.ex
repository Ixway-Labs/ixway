defmodule IxwayWeb.DisplayScanners do
  @moduledoc "Source and template scanners shared by display rules and their counterexamples."

  def empty_state_problems(source) do
    ~r/(<\.empty_state\b(?:[^>{]|\{[^}]*\})*?)(?:\/>|>(.*?)<\/\.empty_state>)/s
    |> Regex.scan(source)
    |> Enum.flat_map(fn [_all, tag | body] -> title_problems(tag) ++ body_problems(body) end)
  end

  defp title_problems(tag) do
    case Regex.run(~r/\btitle="([^"]*)"/, tag) do
      [_, title] ->
        if String.ends_with?(title, ".") or length(String.split(title)) > 8,
          do: ["title #{inspect(title)}"],
          else: []

      nil ->
        []
    end
  end

  defp body_problems([]), do: []

  defp body_problems([body]) do
    body
    |> String.replace(~r/<:action\b.*?<\/:action>/s, "")
    |> String.replace(~r/<%!--.*?--%>/s, "")
    |> String.replace(~r/\{[^}]*\}/, "x")
    |> String.split(~r/<[^>]*>/)
    |> Enum.map(&String.trim(String.replace(&1, ~r/\s+/, " ")))
    |> Enum.filter(&Regex.match?(~r/[.!?]\s+\S/, &1))
    |> Enum.map(&"second sentence in #{inspect(&1)}")
  end

  def unsorted_tables(source) do
    for [{start, _len}] <- Regex.scan(~r/<table\b/, source, return: :index), reduce: 0 do
      acc ->
        end_at = region_end(source, start, "</table>")
        region = binary_part(source, start, end_at - start)

        if sorted?(region) or sort_none?(binary_part(source, 0, start)), do: acc, else: acc + 1
    end
  end

  defp sorted?(region), do: String.contains?(region, ["sort_header", "aria-sort"])

  # Comments stacked directly above the element (only whitespace between),
  # any one of which states `sort: none — <reason>`.
  defp sort_none?(before) do
    case Regex.run(~r/<%!--((?:(?!--%>).)*?)--%>\s*\z/s, before) do
      nil ->
        false

      [all, body] ->
        Regex.match?(~r/\A\s*sort:\s*none\s+—\s+\S/, body) or
          sort_none?(binary_part(before, 0, byte_size(before) - byte_size(all)))
    end
  end

  def heading_prose(source) do
    ~r/<\.page_heading\b/
    |> Regex.scan(source, return: :index)
    |> Enum.count(fn [{start, _len}] -> heading_has_prose?(source, start) end)
  end

  defp heading_has_prose?(source, start) do
    close = find_close(source, start, 0)

    if String.ends_with?(binary_part(source, start, close - start + 1), "/>") do
      false
    else
      end_at = region_end(source, close, "</.page_heading>")

      source
      |> binary_part(close + 1, max(end_at - close - 1, 0))
      |> String.replace("</.page_heading>", "")
      |> bare_prose?()
    end
  end

  # Whatever is left of a heading's inner block once its named slots and
  # comments are taken out.
  defp bare_prose?(inner) do
    inner
    |> String.replace(~r/<:(\w+)\b[^>]*>.*?<\/:\1>/s, "")
    |> String.replace(~r/<%!--.*?--%>/s, "")
    |> String.trim()
    |> Kernel.!=("")
  end

  def alert_info(source), do: source |> String.split("alert-info") |> length() |> Kernel.-(1)

  def badges(source), do: ~r/(?<![\w-])badge(?![\w-])/ |> Regex.scan(source) |> length()

  @prose_words 18
  @subtitle_words 6
  @info_words 45

  def long_prose(source) do
    ~r/~H"""(.*?)"""/s
    |> Regex.scan(source, capture: :all_but_first)
    |> Enum.map(fn [template] -> prose_runs(template) end)
    |> Enum.sum()
  end

  defp prose_runs(template) do
    template
    |> String.replace(~r/<%!--.*?--%>/s, "<x>")
    |> String.replace(~r/<%.*?%>/s, "<x>")
    |> mark_braces()
    |> String.replace(~r/<\.info\b[^>]*>.*?<\/\.info>/s, "<x>")
    |> String.replace(~r/<:info\b[^>]*>.*?<\/:info>/s, "<x>")
    |> String.split(~r/<[^<>]*>/)
    |> Enum.count(&(word_count(&1) >= @prose_words))
  end

  def long_subtitles(source) do
    ~r/\bsubtitle="([^"]*)"/
    |> Regex.scan(source, capture: :all_but_first)
    |> Enum.count(fn [text] -> text |> mark_braces() |> word_count() > @subtitle_words end)
  end

  def long_info(source) do
    ~r/~H"""(.*?)"""/s
    |> Regex.scan(source, capture: :all_but_first)
    |> Enum.flat_map(fn [template] ->
      Regex.scan(~r/<(\.info|:info)\b[^>]*>(.*?)<\/\1>/s, mark_braces(template),
        capture: :all_but_first
      )
    end)
    |> Enum.count(fn [_tag, body] ->
      body |> String.split(~r/<[^<>]*>/) |> Enum.map(&word_count/1) |> Enum.sum() > @info_words
    end)
  end

  # A site is the match's line number and that source line.
  def matches(source, regex) do
    lines = String.split(source, "\n")

    for [{at, _len} | _groups] <- Regex.scan(regex, source, return: :index) do
      line = line_at(source, at)
      {line, lines |> Enum.at(line - 1) |> String.trim() |> String.slice(0, 100)}
    end
  end

  def matches_at(source, regex) do
    lines = String.split(source, "\n")

    for [{at, _len} | _groups] <- Regex.scan(regex, source, return: :index) do
      line = line_at(source, at)
      {at, {line, lines |> Enum.at(line - 1) |> String.trim() |> String.slice(0, 100)}}
    end
  end

  def line_at(source, offset),
    do: length(:binary.matches(binary_part(source, 0, offset), "\n")) + 1

  # Colocated hooks are JavaScript, where `${n} ms` is a template literal.
  # Blanked rather than removed, so line numbers hold.
  def without_scripts(source) do
    Regex.replace(
      ~r/<script :type=\{Phoenix\.LiveView\.ColocatedHook\}.*?<\/script>/s,
      source,
      &String.replace(&1, ~r/[^\n]/, " ")
    )
  end

  # Words are letter runs; an interpolation is one word (`\u0001`).
  defp word_count(text), do: length(Regex.scan(~r/[A-Za-z][A-Za-z'’-]*|\x01/, text))

  # Interpolations and `attr={…}` expressions, innermost first, become one
  # marker. Inside a tag they vanish with it; in text they count as a word.
  defp mark_braces(text) do
    case String.replace(text, ~r/\{[^{}]*\}/, "\x01") do
      ^text -> text
      shorter -> mark_braces(shorter)
    end
  end

  # Brace-aware: `tone={if x > 0, …}` holds a `>` the tag does not end at.
  def find_close(source, at, _depth) when at >= byte_size(source), do: at - 1

  def find_close(source, at, depth) do
    case :binary.at(source, at) do
      ?{ -> find_close(source, at + 1, depth + 1)
      ?} -> find_close(source, at + 1, depth - 1)
      ?> when depth == 0 -> at
      _other -> find_close(source, at + 1, depth)
    end
  end

  def region_end(source, from, closing) do
    case :binary.match(source, closing, scope: {from, byte_size(source) - from}) do
      {at, len} -> at + len
      :nomatch -> byte_size(source)
    end
  end
end
