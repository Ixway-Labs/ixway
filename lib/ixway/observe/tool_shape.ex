defmodule Ixway.Observe.ToolShape do
  @moduledoc """
  Explicit productive tool shapes shared by output parsing and work-product
  detection. Claude Code and Lemieux use different names and path keys;
  names are preserved and arbitrary tools are never case-normalized.

  Codex states a shell call two ways: unified exec's `exec_command` carries
  one `cmd` string, and the legacy `shell` tool an argv list under
  `command` — usually `["bash", "-lc", script]` — whose result is JSON,
  `{"output": …, "metadata": {"exit_code": N}}`.

  A code-mode `exec` program (ADR-0285) is read through
  `Ixway.Dialect.Responses.CodeMode`, never executed, and only when the
  result can be tied to one command without guessing:

    * the program is fully read and states exactly one call, a
      `tools.exec_command` whose `cmd` is a static string literal — a
      program of several calls shares one printed result, which cannot say
      which call printed what, so it is not read at all;
    * the script completed; a running, terminated or failed cell's output
      is not its command's (`output/1` is nil);
    * what the program printed is the result: its `exec_command` result's
      `output` when it printed that object whole, otherwise its text;
    * unless the program printed its command's success (`printed_only?/1`),
      only what that result names — a sha, a URL — may stand, never a
      locator inferred from the command alone.
  """

  alias Ixway.Dialect.Responses.{CodeMode, ToolOutcome}
  alias Ixway.Observe.Blocks

  @files %{
    "Write" => {"file_path", "produced"},
    "Edit" => {"file_path", "edited"},
    "MultiEdit" => {"file_path", "edited"},
    "NotebookEdit" => {"notebook_path", "edited"},
    "write" => {"path", "produced"},
    "edit" => {"path", "edited"}
  }

  @typedoc "The decoded tool name and arguments, with any retained call metadata."
  @type call :: %{
          required(:name) => String.t() | nil,
          required(:input) => map() | String.t(),
          optional(atom()) => term()
        }

  @typedoc "A call with its result text, as the parser and detectors hold it."
  @type result_call :: %{
          required(:name) => String.t() | nil,
          required(:input) => map() | String.t(),
          required(:result) => String.t() | nil,
          optional(atom()) => term()
        }

  @typedoc "The file path and the role the producing call played."
  @type file_shape :: {String.t(), String.t()}

  @doc "Explicit file tool names supported by the parser and detector."
  @spec file_tools() :: [String.t()]
  def file_tools, do: Map.keys(@files)

  @doc "The command of a supported shell call, or nil for absent or unsupported shapes."
  @spec command(call()) :: String.t() | nil
  def command(%{name: name, input: %{"command" => command}}) when name in ["Bash", "bash"] do
    nonempty(command)
  end

  def command(%{name: "exec_command", input: %{"cmd" => cmd}}), do: nonempty(cmd)

  def command(%{name: "shell", input: %{"command" => [_ | _] = argv}}) do
    if Enum.all?(argv, &is_binary/1), do: argv |> argv_command() |> nonempty()
  end

  def command(%{name: "exec", input: program}) when is_binary(program) do
    nonempty(program_command_input(program)["cmd"])
  end

  def command(_call), do: nil

  @doc "The explicitly supplied working directory of a unified exec command."
  @spec workdir(call :: call()) :: String.t() | nil
  def workdir(%{name: "exec_command", input: %{"workdir" => workdir}}), do: nonempty(workdir)

  def workdir(%{name: "exec", input: program}) when is_binary(program),
    do: nonempty(program_command_input(program)["workdir"])

  def workdir(_call), do: nil

  defp program_command_input(program) do
    case CodeMode.program(program) do
      %{complete?: true, calls: [%{name: "exec_command", input: {:ok, %{} = input}}]} -> input
      _other -> nil
    end
  end

  @doc "Pair tool uses with their recorded results in wire order, including reported failures."
  @spec completed_calls(messages :: [map()]) :: [result_call()]
  def completed_calls(messages) do
    blocks = Enum.flat_map(messages, &Map.get(&1, :blocks, []))

    results =
      for %{"type" => "tool_result", "tool_use_id" => id} = block <- blocks,
          is_binary(id),
          into: %{},
          do: {id, block}

    for %{"type" => "tool_use", "id" => id} = use <- blocks,
        result = results[id] do
      %{
        tool_use_id: id,
        name: use["name"],
        input: use["input"] || %{},
        result: result_text(result),
        error?: result["is_error"] == true
      }
    end
  end

  defp result_text(%{"content" => content}) do
    content
    |> Blocks.lift_content()
    |> Enum.flat_map(fn
      %{"type" => type, "text" => text} when type in ["text", "input_text"] and is_binary(text) ->
        [text]

      _other ->
        []
    end)
    |> Enum.join("\n")
  end

  defp result_text(_result), do: ""

  @doc """
  The text a supported shell call's result printed: the legacy Codex
  `shell` result's JSON `output`, a completed code-mode program's printed
  text, any other result as it stands. Nil when a code-mode script did not
  complete, so its output is not its command's.
  """
  @spec output(call :: result_call()) :: String.t() | nil
  def output(%{name: "shell", result: result}) when is_binary(result), do: json_output(result)

  def output(%{name: "exec", result: result}) do
    case CodeMode.evidence(result) do
      %{status: "completed"} -> result |> printed() |> json_output()
      _other -> nil
    end
  end

  def output(%{result: result}) when is_binary(result), do: result
  def output(_call), do: ""

  @doc """
  Whether a Codex shell call's own result reports a failure. Codex results
  carry no error field (`Ixway.Dialect.Responses.ToolOutcome`); an Anthropic
  result states `is_error` instead, so any other call is not failed here.
  """
  @spec failed?(call :: result_call()) :: boolean()
  def failed?(%{name: name, result: result}) when name in ["exec_command", "shell"],
    do: ToolOutcome.error?(result) == true

  def failed?(%{name: "exec"} = call), do: call |> code_mode() |> elem(0) == true
  def failed?(_call), do: false

  @doc """
  Whether a code-mode call stands only on what its result names: its
  program did not print its command's success, so the command alone proves
  nothing ran.
  """
  @spec printed_only?(call :: result_call()) :: boolean()
  def printed_only?(%{name: "exec"} = call), do: call |> code_mode() |> elem(1) != [false]
  def printed_only?(_call), do: false

  # The exec call's and its one command's error states, as ADR-0285 reads
  # them from the printed statuses.
  defp code_mode(%{input: program, result: result}) when is_binary(program) do
    case CodeMode.program(program) do
      %{calls: [_call], complete?: complete?} ->
        CodeMode.attribute(1, complete?, CodeMode.evidence(result))

      _other ->
        {nil, [nil]}
    end
  end

  defp code_mode(_call), do: {nil, [nil]}

  # What the program printed after Codex's status header.
  defp printed(result) do
    case :binary.split(result, "Output:\n") do
      [_header, printed] -> String.trim(printed)
      [_none] -> result
    end
  end

  defp json_output(text) do
    case Jason.decode(text) do
      {:ok, %{"output" => output}} when is_binary(output) -> output
      _other -> text
    end
  end

  # `bash -lc <script>` ran the script; any other argv ran itself.
  defp argv_command([shell, flag, script] = argv) when flag in ["-c", "-lc"] do
    if Path.basename(shell) in ~w(bash sh zsh), do: script, else: Enum.join(argv, " ")
  end

  defp argv_command(argv), do: Enum.join(argv, " ")

  @doc "The path and attribution role of a supported file call, or nil."
  @spec file(call()) :: file_shape() | nil
  def file(%{name: name, input: input}) do
    with {key, role} <- @files[name], path when is_binary(path) <- nonempty(input[key]) do
      {path, role}
    else
      _ -> nil
    end
  end

  defp nonempty(value) when is_binary(value) and value != "", do: value
  defp nonempty(_value), do: nil
end
