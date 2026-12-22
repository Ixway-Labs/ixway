defmodule Ixway.Observe.AIBOM.Definitions do
  @moduledoc """
  Definition hashes for the bill's tools and skills (ADR-0298): what lets a
  reader see a tool or a skill whose definition changed underneath them, and
  compare two bills over time.

  ## Tools

  A tool definition is one block of a request's tools section, and its hash
  is that block's identity (`Ixway.Observe.Blocks.hash/3`, scheme
  `ixway-block-v1-sha256`): SHA-256 over Ixway's canonical encoding with the
  section and role, which a consumer holding the schema cannot easily
  recompute. It is a property, never a CycloneDX native hash. Each tool
  lists its definition hashes with the requests that carried each, and how
  many distinct definitions it had; more than one is drift.

  ## Skills

  A skill body is the user text a harness injects when a skill activates.
  It opens with `Base directory for this skill: <absolute path>`, so the
  stored text and every hash of it embed the user's home directory. The
  block's own hash and its `text_sha256` are therefore never emitted, and
  neither is the path. Where the body's text is stored and not forgotten,
  it is normalised at read time: the header line and the blank lines after
  it are dropped, every remaining occurrence of the path becomes
  `<skill-dir>`, and the result is hashed with SHA-256 (scheme
  `ixway-skill-body-v1-sha256`). A body whose text was not kept is counted
  as unhashed. Whether a harness rewrites SKILL.md before injecting it (front
  matter, argument substitution) is not verified, so the hash need not equal
  a hash of the file.

  Both are configuration: they show to every reader of the bill, leave in
  every export, and are kept when privacy-mode traffic carried them.
  """

  alias Ixway.Observe.AIBOM.Components

  @tool_scheme "ixway-block-v1-sha256"
  @skill_scheme "ixway-skill-body-v1-sha256"
  @header "Base directory for this skill:"

  @doc "The scheme a tool definition hash is published under."
  @spec tool_scheme() :: String.t()
  def tool_scheme, do: @tool_scheme

  @doc "The scheme a normalised skill body hash is published under."
  @spec skill_scheme() :: String.t()
  def skill_scheme, do: @skill_scheme

  @doc """
  `components` with definition facts added: `tools` is
  `Reads.tool_definitions/2`'s result, `skills` `Reads.skill_bodies/1`'s
  rows.
  """
  @spec apply([map()], map(), [map()]) :: [map()]
  def apply(components, tools, skills) do
    tool_hashes = tool_hashes(tools.definitions)
    skill_bodies = skill_bodies(skills)

    Enum.map(components, fn
      %{kind: :tool, id: id} = c -> put_tool(c, Map.get(tool_hashes, id))
      %{kind: :skill, id: id} = c -> put_skill(c, Map.get(skill_bodies, id))
      c -> c
    end)
  end

  # Each definition's request count is the sum over the fingerprints that
  # carried it, so a definition shared by two tool sets counts both.
  defp tool_hashes(definitions) do
    for %{requests: requests, tools: tools} <- definitions,
        {name, hash} <- Enum.uniq(tools),
        is_binary(name),
        reduce: %{} do
      acc ->
        id = Components.definition_tool_id(name)
        hex = Base.encode16(hash, case: :lower)

        Map.update(
          acc,
          id,
          %{hex => requests},
          &Map.update(&1, hex, requests, fn n -> n + requests end)
        )
    end
  end

  defp put_tool(c, nil), do: c

  defp put_tool(c, hashes) do
    facts =
      Map.merge(c.facts, %{
        definition_hashes: observed(hashes),
        definitions_distinct: observed(map_size(hashes)),
        definition_hash_scheme: observed(@tool_scheme)
      })

    %{c | facts: facts}
  end

  defp skill_bodies(rows) do
    rows
    |> Enum.group_by(&Components.skill_id(&1.name))
    |> Map.new(fn {id, bodies} ->
      {hashed, unhashed} = Enum.reduce(bodies, {%{}, 0}, &count_body/2)
      {id, %{hashes: hashed, unhashed: unhashed}}
    end)
  end

  defp count_body(row, {hashed, unhashed}) do
    case normalised_hash(row.content) do
      nil -> {hashed, unhashed + 1}
      hex -> {Map.update(hashed, hex, row.activations, &(&1 + row.activations)), unhashed}
    end
  end

  defp put_skill(c, nil), do: c

  defp put_skill(c, %{hashes: hashes, unhashed: unhashed}) do
    facts =
      Map.merge(c.facts, %{
        body_hashes: if(hashes != %{}, do: observed(hashes)),
        bodies_distinct: observed(map_size(hashes)),
        bodies_unhashed: observed(unhashed),
        body_hash_scheme: observed(@skill_scheme)
      })
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    %{c | facts: facts}
  end

  @doc """
  The normalised hash of a stored skill body's canonical content, or `nil`
  when there is no text or it does not open with the skill header.
  """
  @spec normalised_hash(binary() | nil) :: String.t() | nil
  def normalised_hash(nil), do: nil

  def normalised_hash(content) when is_binary(content) do
    with {:ok, %{"text" => text}} when is_binary(text) <- Jason.decode(content),
         {path, body} <- split_header(text) do
      body
      |> String.replace(path <> "/", "<skill-dir>/")
      |> String.replace(path, "<skill-dir>")
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)
    else
      _no_body -> nil
    end
  end

  defp split_header(text) do
    case text |> String.trim_leading() |> String.split("\n", parts: 2) do
      [@header <> path | rest] ->
        path = path |> String.trim() |> String.trim_trailing("/")
        body = rest |> List.first("") |> String.replace(~r/\A(?:[ \t]*\r?\n)*/, "")
        if path == "", do: nil, else: {path, body}

      _other ->
        nil
    end
  end

  defp observed(nil), do: nil
  defp observed(value), do: %{value: value, basis: :observed}
end
