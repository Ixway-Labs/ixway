defmodule Ixway.Docs.SitePagesTest do
  @moduledoc """
  The public site's own pages (`docs/site/`, built by `mix docs.site`): their
  diagrams follow the same grammar as the configuration guide's
  (`Ixway.Docs.Diagram`), every diagram a page draws exists, and every shell
  block a reader pastes parses.
  """

  use ExUnit.Case, async: true

  alias Ixway.Docs.Diagram

  @root "docs/site"
  @diagram_line ~r/^\{:\s*diagram="([^"]*)"(?:\s+alt="([^"]*)")?\s*\}\s*$/m

  defp pages, do: Path.wildcard(Path.join(@root, "**/*.md"))
  defp diagrams, do: Path.wildcard(Path.join(@root, "**/diagrams/*.svg"))

  test "every site diagram follows the guide diagram grammar" do
    for path <- diagrams() do
      assert {"svg", _attrs, _children} = Diagram.read!(path, path, 1)
    end
  end

  test "every diagram a page draws exists beside it, with alt text" do
    for page <- pages(), [_line, name | alt] <- Regex.scan(@diagram_line, File.read!(page)) do
      path = page |> Path.dirname() |> Path.join("diagrams/#{name}.svg")

      assert File.regular?(path), "#{page} draws #{name}, but #{path} does not exist"
      assert [text] = alt, "#{page} draws #{name} without alt text"
      assert String.trim(text) != "", "#{page} draws #{name} without alt text"
    end
  end

  test "every screenshot a page shows exists in both themes" do
    for page <- pages(),
        [_tag, name] <- Regex.scan(~r/src="images\/([a-z0-9-]+)-light\.webp"/, File.read!(page)) do
      for theme <- ~w(light dark) do
        path = Path.join(@root, "images/#{name}-#{theme}.webp")
        assert File.regular?(path), "#{page} shows #{name}, but #{path} does not exist"
      end
    end
  end

  # An unquoted `<PLACEHOLDER>` is a redirection to the shell, so
  # `export IXWAY_API_KEY=<KEY>` fails before the reader edits it.
  test "every shell block a page shows parses as shell" do
    bash = System.find_executable("bash") || flunk("bash is needed to check the shell blocks")

    blocks = for page <- pages(), block <- shell_blocks(File.read!(page)), do: {page, block}
    assert blocks != []

    for {page, {line, script}} <- blocks do
      {output, status} = System.cmd(bash, ["-n", "-c", script], stderr_to_stdout: true)
      assert status == 0, "#{page}:#{line} has a shell block that does not parse:\n#{output}"
    end
  end

  test "no diagram is left undrawn by any page" do
    drawn =
      for page <- pages(),
          [_line, name | _alt] <- Regex.scan(@diagram_line, File.read!(page)),
          do: page |> Path.dirname() |> Path.join("diagrams/#{name}.svg")

    assert diagrams() -- drawn == []
  end

  # `{first line, script}` for each fenced `sh` block, list indentation removed.
  defp shell_blocks(text) do
    text
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reduce({nil, []}, fn
      {line, number}, {nil, blocks} ->
        case Regex.run(~r/^(\s*)```sh\s*$/, line) do
          [_line, indent] -> {{number + 1, indent, []}, blocks}
          nil -> {nil, blocks}
        end

      {line, _number}, {{start, indent, body}, blocks} ->
        if String.trim(line) == "```" do
          {nil, [{start, body |> Enum.reverse() |> Enum.join("\n")} | blocks]}
        else
          {{start, indent, [String.replace_prefix(line, indent, "") | body]}, blocks}
        end
    end)
    |> elem(1)
  end
end
