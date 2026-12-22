defmodule Ixway.AdrIndexTest do
  @moduledoc """
  The public source must explain its own decision references, including
  clauses cited in immutable migrations. These checks protect the lookup
  structure. Reviewing the meaning of a supersession still requires a reader.
  """
  use ExUnit.Case, async: true

  @index "docs/adr/architecture-decisions.md"
  @reserved ~w(0137 0140)

  defp entries do
    ~r/^### ADR-(\d{4})\n(.*?)(?=^### ADR-\d{4}\n|\z)/ms
    |> Regex.scan(File.read!(@index))
    |> Enum.map(fn [_, id, body] -> {id, String.trim(body)} end)
  end

  test "original anchors survive, stay ordered and are never reassigned" do
    ids = Enum.map(entries(), &elem(&1, 0))
    original = for n <- 1..303, do: String.pad_leading(to_string(n), 4, "0")
    assert Enum.take(ids, 301) == original -- @reserved
    assert ids == Enum.sort(Enum.uniq(ids))
  end

  test "every entry explains the choice and links to a real decision section" do
    guides = Path.wildcard("docs/adr/*.md") -- [@index]
    index = File.read!(@index)

    targets =
      for path <- guides,
          file = Path.basename(path),
          [_, title] <- Regex.scan(~r/^## (.+)$/m, File.read!(path)),
          into: MapSet.new() do
        assert index =~ "](#{file})", "Unlisted guide #{file}"
        anchor = title |> String.downcase() |> String.replace(" ", "-")
        "#{file}##{anchor}"
      end

    for {id, body} <- entries() do
      assert Regex.match?(~r/\.\n\[[^\]]+\]\([a-z-]+\.md#[a-z-]+\)/, body),
             "ADR-#{id} needs an explanation and a decision link"

      for [_, target] <- Regex.scan(~r/\]\(([^)]+\.md#[^)]+)\)/, body) do
        assert MapSet.member?(targets, target), "ADR-#{id} points to missing #{target}"
      end
    end
  end

  test "decisions stand alone without historical checkouts or private trackers" do
    for path <- Path.wildcard("docs/adr/*.md") do
      text = File.read!(path)
      refute text =~ ~r"github\.com/[^/]+/[^/]+/(?:(?:blob|tree)/[0-9a-f]{7,40}/|issues/|pull/)"
      refute text =~ ~r{git show|(?:^|\s)\#\d+\b}m
      refute text =~ ~r"github\.com/Ixway-Labs/(?!ixway/)"
    end
  end

  test "references resolve in contributor, operator, SDK, design and migration sources" do
    lookup = Map.new(entries(), fn {id, body} -> {id, labels(body)} end)

    for path <- source_paths(),
        text = File.read!(path),
        String.contains?(text, ["ADR-", "#adr-", "adr/"]) do
      for [_, id] <- Regex.scan(~r/(?:ADR-|#adr-)(\d{4})/, text) do
        assert Map.has_key?(lookup, id), "Unknown ADR-#{id} in #{path}"
      end

      refute text =~ ~r"adr/\d{4}-[a-z0-9-]+\.md", "Obsolete ADR file link in #{path}"

      for {id, label} <- references(text) do
        assert MapSet.member?(Map.fetch!(lookup, id), label),
               "Missing ADR-#{id} clause #{label} cited by #{path}"
      end
    end
  end

  # Also works in a source archive with no .git directory.
  defp source_paths do
    roots = "{.github,assets,bench,config,deploy,design,docs,lib,priv,scripts,sdk,test}"
    types = "{ex,exs,md,heex,css,js,mjs,ts,json,yml,yaml,py,sh}"

    Path.wildcard("#{roots}/**/*.#{types}", match_dot: true) ++
      Path.wildcard("*.md") ++
      [".reach.exs", "mix.exs"]
  end

  defp labels(body) do
    for [_, label] <- Regex.scan(~r/^- \*\*(?:Alias )?(\S+)\*\* \S/m, body),
        into: MapSet.new(),
        do: label
  end

  # A clause list can wrap across comment lines. Keep dotted identifiers
  # as strings, and distinguish the old section alias from decision 4.
  @reference ~r"""
  ADR-(\d{4})(?:'s|,)?\s+(?:locked\s+|plan\s+)?
  (decisions?\s+\d+(?:(?:\s*[-–/,]\s*|\s+(?:to|and)\s+)\d+)*
  |§(?:\d+(?:\.\d+)?|audit|Context)
  |[DOR]\d+(?:,\s+[DOR]\d+)*|P\d+-[A-Z]|slice\s+\d+)
  """x

  test "wrapped references, ranges, and historical aliases keep their meaning" do
    assert references("ADR-0249 decisions 2\n  # to 4") ==
             [{"0249", "2"}, {"0249", "3"}, {"0249", "4"}]

    assert references("ADR-0082 §4 and ADR-0082 decision 4") == [{"0082", "§4"}, {"0082", "4"}]
    assert references("ADR-0068 §4.3") == [{"0068", "4.3"}]
    assert references("ADR-0212, O1, O13") == [{"0212", "O1"}, {"0212", "O13"}]
  end

  defp references(text) do
    joined = Regex.replace(~r/\s*\n\s*(?:# )?/, text, " ")

    for [_, id, ref] <- Regex.scan(@reference, joined),
        clause <- expand(id, ref),
        do: {id, clause}
  end

  defp expand("0082", "§4"), do: ["§4"]
  defp expand(_, "§" <> name), do: [name]
  defp expand(_, "slice " <> number), do: ["slice" <> number]

  defp expand(_, "decision" <> values) do
    case Regex.run(~r/(\d+) *(?:to|-|–) *(\d+)/, values) do
      [_, first, last] ->
        Enum.map(String.to_integer(first)..String.to_integer(last)//1, &to_string/1)

      nil ->
        List.flatten(Regex.scan(~r/\d+/, values))
    end
  end

  defp expand(_, alias_names), do: String.split(alias_names, ", ")
end
