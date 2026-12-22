defmodule IxwayDocs.Markdown do
  @moduledoc false
  # ExDoc's markdown processor for the guides (loaded by `docs/0` in mix.exs;
  # ex_doc is a dev/test dependency, so this cannot live in lib/).
  #
  # The configuration guide has three constructs of its own that the in-app
  # renderer (`Ixway.Docs.Parser`, `IxwayWeb.Markdown`) understands and plain
  # Earmark does not:
  #
  #   * `{: diagram="name" alt="…"}` on its own line draws
  #     `<page dir>/diagrams/<name>.svg`. Ixway.Docs has already validated the
  #     file at compile time against the diagram grammar (Ixway.Docs.Diagram),
  #     so it is inlined as-is and themed by `.ix-diagram` CSS.
  #   * `:::standalone` … `:::` wraps text that a managed installation's
  #     in-app guide drops. Every reader of these docs runs a standalone
  #     install, so the body is kept and the markers removed.
  #   * `<!-- review: … -->` notes for maintainers, which Earmark would print
  #     when they share a line with prose.
  #
  # With `published: paths` (the public profile), a relative link to a
  # repository Markdown file that the build does not publish (an ADR, the
  # roadmap, a contributor guide) becomes a link to that file on GitHub, so
  # sources keep one relative form for the app, the repo build and the site.
  #
  # Fenced code is left untouched: the authoring guide shows these constructs
  # as examples.

  @diagram ~r/\A\{:\s*diagram="([^"]*)"(?:\s+alt="([^"]*)")?\s*\}\z/
  # Not when quoted in inline code, as the authoring guide does.
  @review ~r/[ \t]*(?<!`)<!--\s*review:.*?-->(?!`)/
  @fence ~r/\A(```|~~~)/
  @link ~r/\]\(([^)\s#]+\.md)(#[^)\s]*)?\)/
  @github "https://github.com/Ixway-Labs/ixway/blob/main/"
  @view_box ~r/viewBox="\s*-?[\d.]+[\s,]+-?[\d.]+[\s,]+([\d.]+)[\s,]+([\d.]+)\s*"/

  def available?, do: ExDoc.Markdown.Earmark.available?()

  def to_ast(text, opts) do
    {published, opts} = Keyword.pop(opts, :published)
    dir = opts |> Keyword.get(:file, ".") |> Path.dirname()

    text
    |> String.split("\n")
    |> rewrite(dir, nil, [])
    |> unpublished_to_github(dir, published)
    |> Enum.join("\n")
    |> ExDoc.Markdown.Earmark.to_ast(opts)
  end

  # `fence` is the open fence marker, or nil outside code.
  defp rewrite([], _dir, _fence, acc), do: Enum.reverse(acc)

  defp rewrite([line | rest], dir, fence, acc) do
    trimmed = String.trim(line)

    cond do
      fence != nil ->
        next = if String.starts_with?(trimmed, fence), do: nil, else: fence
        rewrite(rest, dir, next, [line | acc])

      match = Regex.run(@fence, trimmed) ->
        rewrite(rest, dir, hd(match), [line | acc])

      trimmed in [":::standalone", ":::"] ->
        rewrite(rest, dir, nil, acc)

      match = Regex.run(@diagram, trimmed) ->
        rewrite(rest, dir, nil, ["", diagram(dir, match), "" | acc])

      true ->
        rewrite(rest, dir, nil, [Regex.replace(@review, line, "") | acc])
    end
  end

  defp unpublished_to_github(lines, _dir, nil), do: lines

  defp unpublished_to_github(lines, dir, published) do
    {lines, _fence} =
      Enum.map_reduce(lines, nil, fn line, fence ->
        trimmed = String.trim(line)

        cond do
          fence != nil ->
            {line, if(String.starts_with?(trimmed, fence), do: nil, else: fence)}

          match = Regex.run(@fence, trimmed) ->
            {line, hd(match)}

          true ->
            {Regex.replace(@link, line, &github_link(&1, &2, &3, dir, published)), nil}
        end
      end)

    lines
  end

  defp github_link(whole, path, fragment, dir, published) do
    target = Path.expand(path, dir)
    relative = Path.relative_to_cwd(target)

    if File.regular?(target) and not MapSet.member?(published, relative) and
         not String.starts_with?(relative, ".."),
       do: "](" <> @github <> relative <> fragment <> ")",
       else: whole
  end

  defp diagram(dir, [_line, name | alt]) do
    svg =
      [dir, "diagrams", name <> ".svg"]
      |> Path.join()
      |> File.read!()
      |> String.replace(~r/<!--.*?-->/s, "")
      |> String.replace(~r/\s*\n\s*/, " ")
      |> String.trim()
      |> sized()

    label = alt |> List.first("") |> escape()
    ~s(<figure class="ix-diagram" role="img" aria-label="#{label}">#{svg}</figure>)
  end

  # Natural size, never stretched to the column: the width comes from the
  # viewBox, as in the app.
  defp sized(svg) do
    with [_, width, _height] <- Regex.run(@view_box, svg),
         false <- svg =~ ~r/<svg[^>]*\swidth="/ do
      String.replace(svg, "<svg", ~s(<svg width="#{width}"), global: false)
    else
      _ -> svg
    end
  end

  defp escape(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("\"", "&quot;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end
end
