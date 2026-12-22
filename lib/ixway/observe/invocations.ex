defmodule Ixway.Observe.Invocations do
  @moduledoc """
  What a block says was activated: a skill, a workflow or a typed subagent
  (ADR-0289).

  Harnesses give these packaged instructions names, and the name is on the
  wire. This module reads it from bytes in hand during the block walk, so it
  is stored beside the block's identity and survives a deployment that keeps
  no content, as `prompt_sha256s` does (ADR-0278). It reads nothing else and
  decides nothing about which later calls ran *under* the activation; that is
  a separate, after-accretion question.

  ## Tool calls

  A `tool_use` yields at most one invocation, checked in this order:

  * **`skill`** from a skill tool. `classify.skill_tools` lists them as
    `Tool:path`, where `path` uses `ToolCalls.briefs_at/2`'s grammar.
    The default is Claude Code's `Skill:skill`.
  * **`workflow`** from Claude Code's `Workflow` tool: a saved workflow's
    `name`, or else the `name` in an inline script's `export const meta`.
  * **`agent_type`** from a spawn tool (`classify.spawn_tools`) whose input
    names a `subagent_type`. An absent type is the harness's default agent
    and stays unknown here; it is not guessed.
  * **`skill`** from a call that reads a `skills/<name>/SKILL.md` file
    (or `skills/.<namespace>/<name>/SKILL.md`, Codex's bundled skills). That
    is how Codex and other file-based harnesses load a skill, including a
    command inside a code-mode `exec` program. Calls that write or edit a
    file (`Ixway.Observe.ToolShape.file/1`) and spawn calls are skipped,
    because authoring a skill or briefing a child about one does not
    activate it. A program reading several skills yields the first one.

  ## Text markers

  A user text block can carry one of two Claude Code markers. These are
  stored too, because the slash-command path makes no tool call at all:

  * **`command`**: the `<command-name>/name</command-name>` record of a typed
    slash command. Built-in commands (`/clear`, `/model`) carry the same
    record, so this marker alone does not mean a skill ran.
  * **`skill_body`**: the `Base directory for this skill: <path>` header of
    the skill text the harness injects, for either path. Its name is the
    directory's basename, which drops a plugin namespace.

  Names are trimmed, valid UTF-8, free of control characters and at most
  200 bytes. Anything else is no invocation, never a truncated name.
  """

  alias Ixway.Observe.{ToolCalls, ToolShape}
  alias Ixway.Operator.Settings

  @typedoc "One recognized activation: its kind and the harness's name for it."
  @type t :: %{kind: String.t(), name: String.t()}

  @call_kinds ~w(skill workflow agent_type)
  @marker_kinds ~w(command skill_body)
  @default_skill_tools ~w(Skill:skill)

  @name_bytes 200
  # Markers sit at the start of their block; reading further only costs time.
  @marker_window 1_024
  @skill_body_header "Base directory for this skill:"

  # A directory named exactly `skills`, an optional hidden namespace such as
  # Codex's bundled `.system`, one path segment, then the file. `rg -g
  # 'SKILL.md'` and `skills/*/SKILL.md` name no skill and do not match.
  @skill_file ~r{(?<![A-Za-z0-9_.-])skills/(?:\.[A-Za-z0-9_-]+/)?([A-Za-z0-9][A-Za-z0-9._:-]*)/SKILL\.md(?![A-Za-z0-9_.])}
  @workflow_meta ~r/export\s+const\s+meta\s*=\s*\{[^}]*?\bname\s*:\s*(?:'([^'\n]+)'|"([^"\n]+)"|`([^`\n]+)`)/s
  @command_name ~r{<command-name>/?([^<\s][^<]*)</command-name>}

  @doc "The kinds a tool call's invocation can have, for a filter's options."
  @spec call_kinds() :: [String.t()]
  def call_kinds, do: @call_kinds

  @doc "Every kind a stored block can carry, call kinds and text markers."
  @spec kinds() :: [String.t()]
  def kinds, do: @call_kinds ++ @marker_kinds

  @doc """
  The tools a deployment treats as loading a skill, each with the input
  path that holds the skill's name.

  An entry is `Tool:path`; one without a `:` or with an empty half is
  ignored. A value replaces the shipped list, and an empty list means the
  shipped list, as for `classify.spawn_tools`.
  """
  @spec skill_tools() :: [{tool :: String.t(), path :: String.t()}]
  def skill_tools do
    case Settings.value!("classify.skill_tools") do
      [] -> parse_skill_tools(@default_skill_tools)
      entries -> parse_skill_tools(entries)
    end
  end

  defp parse_skill_tools(entries) do
    for entry <- entries,
        [tool, path] <- [String.split(entry, ":", parts: 2)],
        tool != "" and path != "",
        do: {tool, path}
  end

  @doc """
  The invocation a block records, or `nil`. A `tool_use` is read with
  `of_tool_use/1`; a user `text` block with `of_text/1`.
  """
  @spec of_block(block_type :: String.t(), role :: String.t() | nil, canonical :: map()) ::
          t() | nil
  def of_block("tool_use", _role, canonical), do: of_tool_use(canonical)
  def of_block("text", "user", %{"text" => text}), do: of_text(text)
  def of_block(_block_type, _role, _canonical), do: nil

  @doc "The invocation one `tool_use` block states, or `nil`."
  @spec of_tool_use(raw :: map()) :: t() | nil
  def of_tool_use(%{"name" => tool} = raw) when is_binary(tool) do
    input = Map.get(raw, "input")

    skill_tool(tool, input) || workflow(tool, input) || agent_type(tool, input) ||
      skill_file(tool, input)
  end

  def of_tool_use(_raw), do: nil

  defp skill_tool(tool, input) when is_map(input) do
    Enum.find_value(skill_tools(), fn
      {^tool, path} -> input |> ToolCalls.briefs_at(path) |> first_name("skill")
      _other -> nil
    end)
  end

  defp skill_tool(_tool, _input), do: nil

  defp workflow("Workflow", %{"name" => name}) when is_binary(name),
    do: invocation("workflow", name)

  defp workflow("Workflow", %{"script" => script}) when is_binary(script) do
    case Regex.run(@workflow_meta, script, capture: :all_but_first) do
      nil -> nil
      groups -> groups |> Enum.find(&(&1 != "")) |> then(&invocation("workflow", &1))
    end
  end

  defp workflow(_tool, _input), do: nil

  defp agent_type(tool, %{"subagent_type" => type}) when is_binary(type) do
    if tool in ToolCalls.spawn_tools(), do: invocation("agent_type", type)
  end

  defp agent_type(_tool, _input), do: nil

  defp skill_file(tool, input) do
    cond do
      tool in ToolCalls.spawn_tools() -> nil
      is_map(input) and ToolShape.file(%{name: tool, input: input}) != nil -> nil
      true -> input |> strings() |> Enum.find_value(&skill_in/1)
    end
  end

  defp skill_in(text) do
    case Regex.run(@skill_file, text, capture: :all_but_first) do
      [name] -> invocation("skill", name)
      nil -> nil
    end
  end

  # Every string in an input, maps in key order, so the first match does not
  # depend on map iteration. A code-mode program's input is itself a string.
  defp strings(value) when is_binary(value), do: [value]
  defp strings(value) when is_list(value), do: Enum.flat_map(value, &strings/1)

  defp strings(value) when is_map(value),
    do: value |> Enum.sort_by(&elem(&1, 0)) |> Enum.flat_map(&strings(elem(&1, 1)))

  defp strings(_value), do: []

  @doc "The marker one user text block carries, or `nil`."
  @spec of_text(text :: String.t()) :: t() | nil
  def of_text(text) when is_binary(text) do
    head = text |> binary_part(0, min(byte_size(text), @marker_window)) |> String.trim_leading()

    cond do
      String.starts_with?(head, @skill_body_header) -> skill_body(head)
      String.starts_with?(head, ["<command-message>", "<command-name>"]) -> command(head)
      true -> nil
    end
  end

  def of_text(_text), do: nil

  defp skill_body(head) do
    head
    |> String.replace_prefix(@skill_body_header, "")
    |> String.split("\n", parts: 2)
    |> hd()
    |> String.trim()
    |> String.trim_trailing("/")
    |> case do
      "" -> nil
      path -> invocation("skill_body", Path.basename(path))
    end
  end

  defp command(head) do
    case Regex.run(@command_name, head, capture: :all_but_first) do
      [name] -> invocation("command", name)
      nil -> nil
    end
  end

  defp first_name([name | _rest], kind), do: invocation(kind, name)
  defp first_name([], _kind), do: nil

  defp invocation(kind, name) when is_binary(name) do
    name = String.trim(name)

    if valid_name?(name), do: %{kind: kind, name: name}
  end

  defp invocation(_kind, _name), do: nil

  defp valid_name?(name) do
    name != "" and byte_size(name) <= @name_bytes and String.valid?(name) and
      not String.match?(name, ~r/[[:cntrl:]]/u)
  end
end
