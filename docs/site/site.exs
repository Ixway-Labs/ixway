defmodule IxwayDocs.Site do
  @moduledoc false
  # Build steps of the public site profile (`mix docs.site`) around ExDoc.
  #
  # ExDoc builds an extra's search entries from its raw file (`source_doc`),
  # not from the markdown processor's output. A `<!-- review: … -->` note that
  # `IxwayDocs.Markdown` drops from the HTML would still reach the search
  # index, so `without_review_notes/2` points ExDoc at a copy without the
  # notes. The extra's `source:` stays the original file, which keeps
  # warnings, source paths and the processor's relative-link rewriting on the
  # file an author edits.
  #
  # `check!/2` then scans the built HTML and search index for material that
  # must not ship: review notes, internal Mix task names, the benchmark page's
  # old generator comment and development-only commands.

  @copies "_build/docs-site-src"
  @fence ~r/\A(```|~~~)/
  # The same notes `IxwayDocs.Markdown` drops: not when quoted in inline code.
  @review ~r/[ \t]*(?<!`)<!--\s*review:.*?-->(?!`)/

  @doc "Drops review notes outside fenced code, as the HTML renderer does."
  def strip_review_notes(text) do
    {lines, _fence} =
      text
      |> String.split("\n")
      |> Enum.map_reduce(nil, fn line, fence ->
        trimmed = String.trim(line)

        cond do
          fence != nil ->
            {line, if(String.starts_with?(trimmed, fence), do: nil, else: fence)}

          match = Regex.run(@fence, trimmed) ->
            {line, hd(match)}

          true ->
            {Regex.replace(@review, line, ""), nil}
        end
      end)

    Enum.join(lines, "\n")
  end

  @doc """
  Replaces each Markdown extra that carries a review note with a note-free
  copy under `#{@copies}`, and adds the copy to the sidebar group its
  original belongs to. Returns `{extras, groups_for_extras}`.
  """
  def without_review_notes(extras, groups, copies_dir \\ @copies) do
    {extras, copies} = Enum.map_reduce(extras, [], &copy(&1, &2, copies_dir))
    {extras, Enum.map(groups, &with_copies(&1, groups, Enum.reverse(copies)))}
  end

  defp copy(extra, copies, dir) do
    {path, opts} = if is_tuple(extra), do: extra, else: {extra, []}
    text = if Path.extname(path) == ".md", do: File.read!(path), else: ""
    stripped = strip_review_notes(text)

    if stripped == text do
      {extra, copies}
    else
      target = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(target))
      File.write!(target, stripped)
      {{target, Keyword.put(opts, :source, path)}, [{path, target} | copies]}
    end
  end

  # ExDoc puts an extra in the first group whose pattern matches the path it
  # read, which is now the copy.
  defp with_copies({group, patterns}, groups, copies) do
    own = for {original, target} <- copies, group_of(groups, original) == group, do: target
    {group, List.wrap(patterns) ++ own}
  end

  defp group_of(groups, path) do
    Enum.find_value(groups, fn {group, patterns} ->
      Enum.any?(List.wrap(patterns), &matches?(&1, path)) && group
    end)
  end

  defp matches?(%Regex{} = regex, path), do: Regex.match?(regex, path)
  defp matches?(string, path) when is_binary(string), do: string == path

  @doc """
  Scans a built site's HTML and search index. Returns `[{file, finding}]`;
  empty means nothing disallowed shipped.
  """
  def findings(dir, internal_tasks) do
    patterns =
      [
        {"review note", ~r/<!--\s*review:/},
        {"generator comment", ~r/GENERATED FILE/},
        {"MIX_ENV=test command", ~r/MIX_ENV=test/},
        {"`mix test` command", ~r/\bmix test(?:\.[a-z_]+)?\b/}
      ] ++
        for task <- internal_tasks,
            do: {"internal task #{task}", ~r/(?<![\w.])#{Regex.escape(task)}(?![\w])/}

    files =
      Path.wildcard(Path.join(dir, "*.html")) ++
        Path.wildcard(Path.join(dir, "dist/search_data-*.js"))

    for file <- files,
        text = File.read!(file),
        {finding, regex} <- patterns,
        Regex.match?(regex, text),
        do: {Path.relative_to(file, dir), finding}
  end

  @doc "Raises when `findings/2` reports anything."
  def check!(dir, internal_tasks) do
    case findings(dir, internal_tasks) do
      [] ->
        :ok

      found ->
        lines = Enum.map_join(found, "\n", fn {file, finding} -> "  #{file}: #{finding}" end)

        Mix.raise("""
        The public site contains material that must not ship:
        #{lines}
        Move maintainer commands and review notes out of published pages, or
        reword them (see docs/testing.md and docs/configure/README.md).
        """)
    end
  end
end
