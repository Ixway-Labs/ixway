# Portions of this file are ported from NVIDIA-NeMo/Switchyard (commit cf958179),
# whose source files carry this notice:
#   SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
#   SPDX-License-Identifier: Apache-2.0
defmodule Ixway.Gateway.Routing.Stage.Signals do
  @moduledoc """
  What the conversation's tool-result history says about where the agent is.

  Ported from NVIDIA-NeMo/Switchyard `stage_router` (Apache-2.0), commit
  `cf958179`, file `crates/libsy/src/algorithms/util/tool_signals.rs`. The
  substring tables, the category vocabulary, the sliding window and the
  clean-run guards are that file's, transcribed rather than reinvented, so a
  disagreement with upstream is a bug here rather than a design choice.

  ## What it reads

  One decoded request body, and nothing else. `extract/2` walks the
  conversation and counts four kinds of thing:

    * **tool calls**, classified `:write | :edit | :read | :plan | :other`
      from the tool's name and — for the shell tools every harness spells
      differently — the command it carries. `sed -i` is an edit, a heredoc
      redirect is a write, `grep` is a read, and `./run_tests.sh` is neither.
    * **tool results**, whose text is matched against a severity table:
      `0.3` soft, `0.7` hard, `1.0` critical. Severity is the **max over the
      last `recent_window` results**, so an error persists through the
      recovery turns instead of clearing the moment one clean result lands.
    * **a compaction marker** anywhere in the conversation. It sits in the
      prefix on every later turn, so it self-latches once it fires.
    * **message depth**, the proxy for how far into a run the agent is.

  ## Every dialect, one vocabulary

  A Responses body (Codex CLI) states no `messages` at all, so it is
  projected through `Ixway.Dialect.Responses.block_sections/1` first — the
  one projection ADR-0075 requires every reader of a body's sections to
  apply, and the one that turns a `function_call` /
  `function_call_output` pair into the `tool_use` / `tool_result` blocks
  Anthropic states natively. OpenAI chat is the third shape: its calls ride
  an assistant message's `tool_calls` and its results are whole messages
  with `role: "tool"`, which this module reads directly because no
  projection into the block vocabulary exists for it.

  ## Bounded on purpose

  Upstream lowercases each tool-result text whole. On this plane a single
  `tool_result` runs to hundreds of kilobytes and this runs inside
  `Ixway.Gateway.Router.route/2`, under the passthrough TTFT ceiling — so
  each text is scanned as its first #{16_384} plus last #{16_384} **bytes**
  rather than in full. Errors head a result and test summaries tail it, so
  both ends are kept; a pattern buried in the middle of a very large result
  is the one thing this can miss that upstream would not.

  Bytes, and `binary_part/3`, deliberately: `String.slice/3` counts
  *graphemes*, and a negative offset makes it walk every grapheme in the
  binary to find the one it starts at — which is the whole 400KB the bound
  exists to avoid, paid to take the last 16KB of it. Both cut points are
  moved off a UTF-8 continuation byte first, so a truncated scan never hands
  `String.downcase/1` half a character.

  The same bound applies to the windowed counts: every signal is taken over
  the last `recent_window` results, `no_error_streak` included, so nothing
  here walks a conversation whose length the client chooses.
  """

  alias Ixway.Dialect.Gemini
  alias Ixway.Dialect.Responses

  @soft 0.3
  @hard 0.7
  @critical 1.0

  @default_recent_window 3

  @scan_head_bytes 16_384
  @scan_tail_bytes 16_384

  # {name, severity, lowercase substrings — any hit fires the pattern}
  @error_patterns [
    {"oom", @critical, ["out of memory", "memoryerror", "cannot allocate memory"]},
    {"connection_refused", @critical,
     ["connection refused", "connectionrefusederror", "econnrefused"]},
    {"traceback", @hard, ["traceback (most recent call last)"]},
    {"import_error", @hard, ["modulenotfounderror:", "importerror:", "no module named "]},
    {"cmd_not_found", @hard, ["command not found", "not found\n", "/usr/bin/env: "]},
    {"assertion", @hard, ["assertionerror"]},
    {"value_error", @hard, ["valueerror:"]},
    {"syntax_error", @hard, ["syntaxerror:"]},
    {"timeout", @hard, ["timed out", "timeouterror", "timeout expired", "deadline exceeded"]},
    # "file does not exist" is anchored deliberately: a bare "does not exist"
    # fires on `ls` output and on ordinary prose.
    {"no_such_file", @hard,
     ["filenotfounderror:", "no such file or directory", "file does not exist"]},
    {"exit_nonzero", @soft,
     ["exit code 1", "exit code 2", "exit status 1", "returned non-zero", "exited with code"]}
  ]

  @edit_tool_names ~w(edit multiedit notebookedit str_replace str_replace_based_edit_tool
                      apply_patch text_editor patch)
  @write_tool_names ~w(write create_file new_file write_file)
  @read_tool_names ~w(read view read_file search_files)
  @plan_tool_names ~w(todowrite todo_write todo update_plan)
  @bash_tool_names ~w(bash shell_command shell local_shell_call terminal exec_command)

  @bash_write_patterns [
    "cat >",
    "cat >>",
    "echo >",
    "echo >>",
    "tee ",
    "printf >",
    "printf >>",
    "> /",
    ">> /",
    "<< 'eof'",
    "<<eof",
    "<<'eof'",
    "<< eof"
  ]
  @python_write_patterns ["write_text(", "writelines(", ".write("]
  @bash_edit_patterns [
    "sed -i",
    "sed --in-place",
    "awk -i inplace",
    "awk 'inplace=1'",
    "patch ",
    "patch -p",
    "perl -i",
    "perl -p -i",
    "perl -pi"
  ]
  @bash_read_patterns [
    "cat /",
    "cat ./",
    "cat ../",
    "grep ",
    "ls ",
    "ls -",
    "find ",
    "head ",
    "tail ",
    "wc ",
    "diff ",
    "which ",
    "ps ",
    "df ",
    "du ",
    "stat ",
    "file ",
    "less ",
    "more "
  ]

  # Prefer false negatives: tests_passed pushes toward the efficient tier, so
  # a false positive drops tier on an unfinished task.
  @test_pass_phrases [
    " passed",
    "passed in",
    "tests passed",
    "all tests passed",
    "test ok",
    "test result: ok",
    "passed.\n",
    "tests pass",
    "\nok ",
    "✓ "
  ]
  @test_failure_literal ["✗ ", "fatal:", "assertionerror", "error:"]
  @numeric_failure_keywords ["failed", "failure", "failures", "errors", "error"]

  # Claude Code's compaction preamble. Ordinary task text never carries it.
  @compaction_marker "session is being continued"

  @type category :: :write | :edit | :read | :plan | :other

  @type t :: %{
          severity: float(),
          no_error_streak: non_neg_integer(),
          tests_passed: boolean(),
          compaction_seen: boolean(),
          tool_results_seen: non_neg_integer(),
          turn_depth: non_neg_integer(),
          write_count: non_neg_integer(),
          edit_count: non_neg_integer(),
          read_count: non_neg_integer(),
          todowrite_count: non_neg_integer(),
          recent_write_count: non_neg_integer(),
          recent_edit_count: non_neg_integer(),
          recent_read_count: non_neg_integer(),
          recent_todowrite_count: non_neg_integer()
        }

  @doc "The window `recent_*` counts and windowed severity are taken over when none is given."
  @spec default_recent_window() :: pos_integer()
  def default_recent_window, do: @default_recent_window

  @doc "Severity constants, so a caller can name `0.7` rather than spell it."
  @spec soft() :: float()
  def soft, do: @soft

  @doc "Returns the severity assigned to hard tool failures such as timeouts."
  @spec hard() :: float()
  def hard, do: @hard

  @doc "Returns the severity assigned to critical failures such as memory exhaustion."
  @spec critical() :: float()
  def critical, do: @critical

  @doc """
  Extracts the signals from one decoded request body.

  A body with no conversation yields the zero signal rather than an error:
  every field is inspectable, and "nothing has happened yet" is a legitimate
  reading of a first request.
  """
  @spec extract(body :: map() | nil, recent_window :: pos_integer()) :: t()
  def extract(body, recent_window \\ @default_recent_window)

  def extract(%{} = body, recent_window) when is_integer(recent_window) and recent_window > 0 do
    body |> messages() |> from_messages(recent_window)
  end

  def extract(_body, recent_window) when is_integer(recent_window) and recent_window > 0,
    do: from_messages([], recent_window)

  # ADR-0075's projection, applied first and unconditionally: a Responses
  # body states none of the three sections at the top level, and this is the
  # function that turns its `function_call` / `function_call_output` items
  # into the block vocabulary the walk below is written in.
  defp messages(%{"input" => input} = body) when is_list(input) or is_binary(input) do
    body |> Responses.block_sections() |> Map.get("messages", [])
  end

  defp messages(%{"contents" => contents} = body) when is_list(contents) do
    body |> Gemini.block_sections() |> Map.get("messages", [])
  end

  defp messages(%{"messages" => messages}) when is_list(messages), do: messages
  defp messages(_body), do: []

  defp from_messages(messages, recent_window) do
    {calls, texts, compacted, results} =
      Enum.reduce(messages, {[], [], false, 0}, fn message, acc ->
        walk_message(message, acc, recent_window)
      end)

    calls = Enum.reverse(calls)
    texts = Enum.reverse(texts)

    counts = count_calls(calls, recent_window)

    Map.merge(counts, %{
      severity: windowed_severity(texts, recent_window),
      no_error_streak: no_error_streak(texts, recent_window),
      tests_passed: tests_passed?(texts, recent_window),
      compaction_seen: compacted,
      tool_results_seen: results,
      turn_depth: length(messages)
    })
  end

  # OpenAI chat states a result as a whole message rather than a block, so
  # the two message shapes are read by different clauses and land in the
  # same three accumulators.
  defp walk_message(
         %{"role" => "tool"} = message,
         {calls, texts, compacted, results},
         recent_window
       ) do
    {calls, push_text(texts, message["content"], recent_window), compacted, results + 1}
  end

  defp walk_message(%{} = message, acc, recent_window) do
    acc = message |> Map.get("tool_calls") |> walk_tool_calls(acc)
    message |> Map.get("content") |> walk_content(acc, recent_window)
  end

  defp walk_message(_message, acc, _recent_window), do: acc

  defp walk_tool_calls(calls_field, {calls, texts, compacted, results})
       when is_list(calls_field) do
    {Enum.reduce(calls_field, calls, &[openai_call(&1) | &2]), texts, compacted, results}
  end

  defp walk_tool_calls(_calls_field, acc), do: acc

  defp openai_call(%{"function" => %{} = function}),
    do: {to_string(function["name"] || ""), command_of(function["arguments"])}

  defp openai_call(%{} = call), do: {to_string(call["name"] || ""), command_of(call["arguments"])}
  defp openai_call(_call), do: {"", nil}

  defp walk_content(content, acc, _recent_window) when is_binary(content) do
    {calls, texts, compacted, results} = acc
    {calls, texts, compacted or compacted?(content), results}
  end

  defp walk_content(content, acc, recent_window) when is_list(content),
    do: Enum.reduce(content, acc, &walk_block(&1, &2, recent_window))

  defp walk_content(_content, acc, _recent_window), do: acc

  defp walk_block(
         %{"type" => "tool_use"} = block,
         {calls, texts, compacted, results},
         _recent_window
       ) do
    call = {to_string(block["name"] || ""), command_of(block["input"])}
    {[call | calls], texts, compacted, results}
  end

  # Counted per block and before the empty-text filter: a message batching N
  # results contributes N, and an empty result is still a result.
  defp walk_block(
         %{"type" => "tool_result"} = block,
         {calls, texts, compacted, results},
         recent_window
       ) do
    {calls, push_text(texts, block["content"], recent_window), compacted, results + 1}
  end

  defp walk_block(
         %{"type" => "text", "text" => text},
         {calls, texts, compacted, results},
         _recent_window
       )
       when is_binary(text) do
    {calls, texts, compacted or compacted?(text), results}
  end

  defp walk_block(_block, acc, _recent_window), do: acc

  # Results arrive oldest to newest, while `texts` is held newest first. Keep
  # only the tail that all downstream readers inspect; `results` still counts
  # every block, including an empty one that contributes no text.
  defp push_text(texts, content, recent_window) do
    case result_text(content) do
      "" -> texts
      text -> [text | texts] |> Enum.take(recent_window)
    end
  end

  defp result_text(content) when is_binary(content), do: content

  defp result_text(content) when is_list(content) do
    content
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => text} when is_binary(text) -> [text]
      text when is_binary(text) -> [text]
      _other -> []
    end)
    |> Enum.join("\n")
  end

  defp result_text(_content), do: ""

  @doc """
  The severity a single tool-result text scores, and which patterns fired.

  The maximum across every matching pattern, not the first: `exit code 1`
  beside a traceback is a hard error, not a soft one.
  """
  @spec classify_text(String.t()) :: {float(), [String.t()]}
  def classify_text(text) when is_binary(text) do
    lower = scannable(text)

    Enum.reduce(@error_patterns, {0.0, []}, fn {name, severity, substrings}, {max, names} ->
      if Enum.any?(substrings, &String.contains?(lower, &1)) do
        {Kernel.max(max, severity), [name | names]}
      else
        {max, names}
      end
    end)
    |> then(fn {severity, names} -> {severity, Enum.reverse(names)} end)
  end

  @doc """
  How a tool call buckets, from its name and — for the shell tools — its command.

  `command` is the lowercased command line, or `nil` for a tool whose
  category comes from its name alone.
  """
  @spec classify_call(name :: String.t(), command :: String.t() | nil) :: category()
  def classify_call(name, command) when is_binary(name) do
    lower = String.downcase(name)

    cond do
      lower in @write_tool_names -> :write
      lower in @edit_tool_names -> :edit
      lower in @read_tool_names -> :read
      lower in @plan_tool_names -> :plan
      lower in @bash_tool_names and is_binary(command) -> classify_command(command)
      true -> :other
    end
  end

  # Redirection and in-place editing trump a read-like operand: `cat /x > y`
  # writes, whatever the `cat` says.
  defp classify_command(command) do
    cond do
      Enum.any?(@bash_write_patterns, &String.contains?(command, &1)) ->
        :write

      String.contains?(command, "python") and
          Enum.any?(@python_write_patterns, &String.contains?(command, &1)) ->
        :write

      Enum.any?(@bash_edit_patterns, &String.contains?(command, &1)) ->
        :edit

      Enum.any?(@bash_read_patterns, &String.contains?(command, &1)) ->
        :read

      true ->
        :other
    end
  end

  # Harnesses name the shell argument `command`, `cmd`, or `input`; anything
  # else is a tool whose category comes from its name. Responses sends the
  # arguments as a JSON string rather than an object.
  defp command_of(arguments) when is_binary(arguments) do
    case Jason.decode(arguments) do
      {:ok, %{} = decoded} -> command_of(decoded)
      _not_an_object -> nil
    end
  end

  defp command_of(%{} = arguments) do
    Enum.find_value(["command", "cmd", "input"], fn key ->
      arguments |> Map.get(key) |> command_text()
    end)
  end

  defp command_of(_arguments), do: nil

  defp command_text(text) when is_binary(text), do: String.downcase(text)

  defp command_text(parts) when is_list(parts) do
    case parts |> Enum.filter(&is_binary/1) |> Enum.join(" ") do
      "" -> nil
      joined -> String.downcase(joined)
    end
  end

  defp command_text(_value), do: nil

  # Windowed: the max over the last `recent_window` results, so an error
  # decays out of the window rather than clearing on the next clean result.
  defp windowed_severity(texts, recent_window) do
    texts
    |> Enum.take(-max(recent_window, 1))
    |> Enum.reduce(0.0, fn text, max ->
      {severity, _patterns} = classify_text(text)
      Kernel.max(max, severity)
    end)
  end

  # Windowed like everything else here, and unlike upstream: this counts back
  # from the newest result *within* `recent_window`, so the number saturates
  # at the window rather than classifying every result in a conversation to
  # find the first error. It is recorded on the replay and read by nothing —
  # an unbounded scan on the request path for a field no scorer consults is a
  # cost with no reader. The deviation is declared in
  # `Ixway.Gateway.Routing.Stage`'s list.
  defp no_error_streak(texts, recent_window) do
    texts
    |> Enum.take(-max(recent_window, 1))
    |> Enum.reverse()
    |> Enum.reduce_while(0, fn text, streak ->
      case classify_text(text) do
        {severity, _patterns} when severity > 0.0 -> {:halt, streak}
        _clean -> {:cont, streak + 1}
      end
    end)
  end

  defp tests_passed?(texts, recent_window) do
    texts
    |> Enum.take(-max(recent_window, 1))
    |> Enum.any?(fn text ->
      lower = scannable(text)

      Enum.any?(@test_pass_phrases, &String.contains?(lower, &1)) and
        not Enum.any?(@test_failure_literal, &String.contains?(lower, &1)) and
        not nonzero_failure_count?(lower)
    end)
  end

  # A failure keyword preceded (modulo whitespace) by a nonzero integer.
  # Without the nonzero guard cargo's "0 failed" and go's "0 errors" read as
  # failures on a clean run; without the word boundary "errored" does.
  defp nonzero_failure_count?(lower) do
    Enum.any?(@numeric_failure_keywords, &keyword_with_nonzero_count?(lower, &1))
  end

  defp keyword_with_nonzero_count?(lower, keyword) do
    lower
    |> :binary.matches(keyword)
    |> Enum.any?(fn {start, length} ->
      boundary_after?(lower, start + length) and nonzero_digits_before?(lower, start)
    end)
  end

  defp boundary_after?(lower, position) do
    case :binary.part(lower, position, min(1, byte_size(lower) - position)) do
      "" -> true
      <<char>> -> not (char in ?a..?z or char in ?A..?Z or char in ?0..?9)
      _multibyte -> true
    end
  end

  # Walks back over whitespace, then over digits, and no further. The prefix
  # is up to the whole scanned text and there can be many matches in it, so
  # copying it per match would make this quadratic in the result's length.
  defp nonzero_digits_before?(lower, position) do
    position |> skip_whitespace_back(lower) |> digits_back(lower, false)
  end

  defp skip_whitespace_back(0, _lower), do: 0

  defp skip_whitespace_back(index, lower) do
    if :binary.at(lower, index - 1) in [?\s, ?\t, ?\n, ?\r, ?\v, ?\f],
      do: skip_whitespace_back(index - 1, lower),
      else: index
  end

  defp digits_back(0, _lower, nonzero?), do: nonzero?

  defp digits_back(index, lower, nonzero?) do
    case :binary.at(lower, index - 1) do
      digit when digit in ?0..?9 -> digits_back(index - 1, lower, nonzero? or digit != ?0)
      _not_a_digit -> nonzero?
    end
  end

  defp compacted?(text) when is_binary(text),
    do: text |> scannable() |> String.contains?(@compaction_marker)

  # The bounded scan described in the moduledoc. `byte_size/1` is the trigger
  # rather than `String.length/1` because it is a pointer read, and it errs
  # toward truncating sooner than a character count would. Both cuts are
  # `binary_part/3` — constant time, and no grapheme walk of the bytes being
  # thrown away.
  defp scannable(text) do
    size = byte_size(text)

    if size <= @scan_head_bytes + @scan_tail_bytes do
      String.downcase(text)
    else
      head = binary_part(text, 0, boundary_at_or_before(text, @scan_head_bytes))
      tail_start = boundary_at_or_after(text, size - @scan_tail_bytes)
      tail = binary_part(text, tail_start, size - tail_start)
      String.downcase(head <> "\n" <> tail)
    end
  end

  # A byte matching `0b10xxxxxx` continues the character that began before
  # it, so cutting there splits one in half and `String.downcase/1` is handed
  # an invalid binary. The head's end moves back off one and the tail's start
  # moves forward off one — at most three bytes either way, since that is the
  # longest a UTF-8 continuation run gets.
  defp boundary_at_or_before(_text, 0), do: 0

  defp boundary_at_or_before(text, index) do
    if continuation_byte?(:binary.at(text, index)),
      do: boundary_at_or_before(text, index - 1),
      else: index
  end

  defp boundary_at_or_after(text, index) do
    if index < byte_size(text) and continuation_byte?(:binary.at(text, index)),
      do: boundary_at_or_after(text, index + 1),
      else: index
  end

  defp continuation_byte?(byte), do: byte >= 0x80 and byte <= 0xBF

  # One pass, cumulative and windowed together. The window is over the last
  # `recent_window` *calls*, which is a different list from the results the
  # severity window is taken over.
  defp count_calls(calls, recent_window) do
    recent_start = max(length(calls) - recent_window, 0)

    calls
    |> Enum.with_index()
    |> Enum.reduce(zero_counts(), fn {{name, command}, index}, counts ->
      case classify_call(name, command) do
        :other -> counts
        category -> bump(counts, category, index >= recent_start)
      end
    end)
  end

  defp zero_counts do
    %{
      write_count: 0,
      edit_count: 0,
      read_count: 0,
      todowrite_count: 0,
      recent_write_count: 0,
      recent_edit_count: 0,
      recent_read_count: 0,
      recent_todowrite_count: 0
    }
  end

  defp bump(counts, category, recent?) do
    {total, recent} = keys(category)
    counts = Map.update!(counts, total, &(&1 + 1))
    if recent?, do: Map.update!(counts, recent, &(&1 + 1)), else: counts
  end

  defp keys(:write), do: {:write_count, :recent_write_count}
  defp keys(:edit), do: {:edit_count, :recent_edit_count}
  defp keys(:read), do: {:read_count, :recent_read_count}
  defp keys(:plan), do: {:todowrite_count, :recent_todowrite_count}
end
