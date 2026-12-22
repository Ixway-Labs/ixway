defmodule Ixway.Dialect.Responses.ToolOutcome do
  @moduledoc """
  Whether a Responses tool output reports a failure: `true`, `false`, or
  `nil` when its text follows no convention recognised here.

  `function_call_output` and `custom_tool_call_output` carry no error field.
  Codex keeps a per-output `success` flag internally and does not serialize
  it, so failure is visible only in the output text its handlers format. An
  Anthropic `tool_result` without `is_error` is a success; a Responses output
  without a recognised status line is not evidence of anything, and reading
  it as success would let one unrecognised output mark an identical failed
  call "recovered".

  Recognised, from codex-cli 0.147–0.166 handlers:

    * code mode (`exec`/`wait`): only `Script failed` decides here. Whether
      a completed script failed depends on the calls its program made, which
      only the paired call can see (`Ixway.Dialect.Responses.CodeMode`,
      ADR-0285), so every other script status is left unknown at this layer.
    * unified exec (`exec_command`, `write_stdin`): a header line
      `Process exited with code N` before `Output:`; `Process running with
      session ID …` is still pending.
    * shell (freeform): a first line `Exit code: N`.
    * legacy shell JSON: `{"output": …, "metadata": {"exit_code": N}}`.
    * `unsupported call: …` / `unsupported custom tool call: …` and
      `command timed out after …`: failures.

  `Script terminated` (the model stopped its own cell) and `aborted by user`
  are interruptions, not tool failures, and stay unknown.

  Only the first part of an array output and the header lines before
  `Output:` are read, so the cost is bounded by the header, not the output.
  """

  alias Ixway.Chat.Canonical
  alias Ixway.Dialect.Responses.CodeMode

  @header_lines 8

  @doc """
  The atom key `Ixway.Dialect.Responses.block_sections/1` sets on a projected
  `tool_result` to carry this verdict to the observation plane.

  An atom: a decoded wire body only has string keys, so no client can forge
  it, and `Ixway.Observe.Blocks.canonicalize/1` drops it, so it never changes
  a block's hash or stored content.
  """
  @spec key() :: atom()
  def key, do: :ixway_is_error

  @doc """
  A Chat Completions message list in the canonical vocabulary, with this
  module's verdict beside each `role: "tool"` result.

  Chat tool messages carry no error field either, so the Anthropic reading
  ("absent means success") is as wrong for them as for Responses outputs.
  Observation-only, like `Ixway.Dialect.Responses.block_sections/1`:
  `Ixway.Chat.Canonical.messages/1` stays the projection egress reads, and on
  any other message this is that function.
  """
  @spec chat_messages(messages :: term()) :: [term()]
  def chat_messages(messages) do
    messages
    |> List.wrap()
    |> Enum.map(fn
      %{"role" => "tool"} = message ->
        %{"content" => [result]} = projected = Canonical.message(message)
        verdict = error?(message["content"])
        %{projected | "content" => [Map.put(result, key(), verdict)]}

      message ->
        Canonical.message(message)
    end)
  end

  @doc "Returns the tool failure verdict, preserving nil when the output carries no conclusive status."
  @spec error?(output :: term()) :: boolean() | nil
  def error?(output) do
    case CodeMode.evidence(output) do
      %{status: "failed"} -> true
      %{} -> nil
      nil -> output |> head() |> verdict()
    end
  end

  defp head(output) when is_binary(output), do: output
  defp head([%{"text" => text} | _parts]) when is_binary(text), do: text
  defp head(_output), do: nil

  defp verdict(nil), do: nil
  defp verdict("unsupported call: " <> _rest), do: true
  defp verdict("unsupported custom tool call: " <> _rest), do: true
  defp verdict("command timed out after " <> _rest), do: true
  defp verdict("{" <> _rest = json), do: legacy_shell(json)

  defp verdict(text) do
    # Wrapped, because `Enum.find_value/2` skips a `false` — the success case.
    case text |> header() |> Enum.find_value(&exit_line/1) do
      {:exit, error?} -> error?
      nil -> nil
    end
  end

  defp header(text) do
    text
    |> String.split("\n", parts: @header_lines + 1)
    |> Enum.take(@header_lines)
    |> Enum.take_while(&(not String.starts_with?(&1, "Output:")))
  end

  defp exit_line("Exit code: " <> code), do: nonzero(code)
  defp exit_line("Process exited with code " <> code), do: nonzero(code)
  defp exit_line(_line), do: nil

  defp nonzero(code) do
    case Integer.parse(String.trim(code)) do
      {code, ""} -> {:exit, code != 0}
      _other -> nil
    end
  end

  defp legacy_shell(json) do
    case Jason.decode(json) do
      {:ok, %{"metadata" => %{"exit_code" => code}}} when is_integer(code) -> code != 0
      _other -> nil
    end
  end
end
