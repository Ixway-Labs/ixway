defmodule Ixway.Observe.NetworkTargets.Shell do
  @moduledoc """
  Splits a shell script into the simple commands it runs, as argv lists.

  A reader, not a shell: nothing is expanded or executed. It knows what an
  agent's one-liners are made of — quotes, escapes, `&&`/`||`/`;`/`|`
  chains, subshells, `$(…)` and backtick substitutions (read as commands of
  their own), redirections (whose targets are files, not arguments),
  comments and heredoc bodies (data, skipped) — and strips the wrappers
  that run another program (`sudo`, `env VAR=x`, `timeout 30`, `xargs`,
  `bash -lc '…'`, `eval`). A word still holding `$VAR` keeps it verbatim,
  so a destination built at run time is recognizably dynamic.

  Input is bounded (`@max_bytes`) and nesting is bounded (`@max_depth`); a
  script past either is read only as far as the bound.
  """

  @max_bytes 65_536
  @max_depth 4

  @shells ~w(bash sh zsh dash ksh fish ash)

  # Wrappers whose own options take a value, so the value is not the program.
  @wrapper_value_options %{
    "sudo" => ~w(-u -g -h -p -C -D -r -t -U -T),
    "env" => ~w(-u -C -S),
    "nice" => ~w(-n),
    "ionice" => ~w(-c -n -p),
    "timeout" => ~w(-s -k --signal --kill-after),
    "xargs" => ~w(-I -n -P -L -d -E -s -a -i),
    "watch" => ~w(-n -d),
    "stdbuf" => ~w(-i -o -e),
    "caffeinate" => ~w(-t -w)
  }
  @plain_wrappers ~w(time nohup command exec builtin noglob unbuffer then do else elif if while until ! { ( -- \))

  @doc "The simple commands of `script`, wrappers stripped, as argv lists."
  @spec commands(script :: String.t()) :: [[String.t()]]
  def commands(script) when is_binary(script), do: commands(script, 0)

  @doc ~s(The commands an argv list runs: `["bash", "-lc", script]` reads the script.)
  @spec argv_commands(argv :: [String.t()]) :: [[String.t()]]
  def argv_commands(argv) when is_list(argv), do: expand([argv], 0)

  defp commands(script, depth) when depth <= @max_depth do
    script = binary_part(script, 0, min(byte_size(script), @max_bytes))
    state = scan(script, new_state())
    state = finish_command(finish_word(state))

    expand(Enum.reverse(state.commands), depth) ++
      Enum.flat_map(Enum.reverse(state.nested), &commands(&1, depth + 1))
  end

  defp commands(_script, _depth), do: []

  defp new_state,
    do: %{word: nil, words: [], commands: [], nested: [], heredocs: [], skip: false}

  # Wrappers off, then `sh -c script` and `eval` read as their scripts.
  defp expand(argvs, depth) do
    Enum.flat_map(argvs, fn argv ->
      case unwrap(argv) do
        [] -> []
        [program | args] = command -> inner(Path.basename(program), args, command, depth)
      end
    end)
  end

  defp inner(shell, args, command, depth) when shell in @shells do
    case shell_script(args) do
      nil -> [command]
      script -> commands(script, depth + 1)
    end
  end

  defp inner("eval", args, _command, depth), do: commands(Enum.join(args, " "), depth + 1)
  defp inner(_program, _args, command, _depth), do: [command]

  # `-c script`, `-lc script`, `-o pipefail -c script`; a script file or no
  # flag is a program the reader cannot see.
  defp shell_script(["-o", _option | rest]), do: shell_script(rest)

  defp shell_script(["-" <> flags, next | rest]) when flags != "" do
    if String.contains?(flags, "c") and not String.starts_with?(flags, "-"),
      do: next,
      else: shell_script([next | rest])
  end

  defp shell_script(_args), do: nil

  @doc false
  @spec unwrap(argv :: [String.t()]) :: [String.t()]
  def unwrap([word | rest] = argv) do
    cond do
      assignment?(word) -> unwrap(rest)
      word in @plain_wrappers -> unwrap(rest)
      Map.has_key?(@wrapper_value_options, word) -> unwrap(wrapper_args(word, rest))
      true -> argv
    end
  end

  def unwrap([]), do: []

  defp assignment?(word), do: Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*=/, word)

  # Drop a wrapper's options (and their values), its assignments, and
  # `timeout`'s duration, leaving the program it runs.
  defp wrapper_args(wrapper, ["-" <> _ = option, value | rest]) do
    if option in @wrapper_value_options[wrapper],
      do: wrapper_args(wrapper, rest),
      else: wrapper_args(wrapper, [value | rest])
  end

  defp wrapper_args("timeout", [duration | rest]) do
    if Regex.match?(~r/\A[0-9.]+[smhd]?\z/, duration), do: rest, else: [duration | rest]
  end

  defp wrapper_args(wrapper, [word | rest] = args) do
    if String.starts_with?(word, "-") or assignment?(word),
      do: wrapper_args(wrapper, rest),
      else: args
  end

  defp wrapper_args(_wrapper, []), do: []

  # -- the lexer ---------------------------------------------------------

  defp scan(<<>>, state), do: state
  defp scan(<<"\\\n", rest::binary>>, state), do: scan(rest, state)
  defp scan(<<"\\", c::utf8, rest::binary>>, state), do: scan(rest, append(state, <<c::utf8>>))

  defp scan(<<c, rest::binary>>, state) when c in [?\s, ?\t, ?\r],
    do: scan(rest, finish_word(state))

  defp scan(<<"\n", rest::binary>>, state) do
    state = state |> finish_word() |> finish_command()
    {rest, state} = skip_heredocs(rest, state)
    scan(rest, state)
  end

  defp scan(<<"#", rest::binary>>, %{word: nil} = state), do: rest |> skip_line() |> scan(state)
  defp scan(<<"<<<", rest::binary>>, state), do: scan(rest, redirect(state))
  defp scan(<<"<<", rest::binary>>, state), do: heredoc(rest, finish_word(state))

  defp scan(<<c, "(", rest::binary>>, state) when c in [?<, ?>] do
    {inner, rest} = balanced(rest, 1, [])
    scan(rest, nest(finish_word(state), inner))
  end

  defp scan(<<c, "&", rest::binary>>, state) when c in [?<, ?>], do: scan(rest, redirect(state))
  defp scan(<<"&>", rest::binary>>, state), do: scan(rest, redirect(state))
  defp scan(<<c, rest::binary>>, state) when c in [?<, ?>], do: scan(rest, redirect(state))
  defp scan(<<"'", rest::binary>>, state), do: single(rest, state)
  defp scan(<<"\"", rest::binary>>, state), do: double(rest, state)

  defp scan(<<"$(", rest::binary>>, state) do
    {inner, rest} = balanced(rest, 1, [])
    scan(rest, state |> nest(inner) |> append("$"))
  end

  defp scan(<<"`", rest::binary>>, state) do
    {inner, rest} = until(rest, ?`, [])
    scan(rest, state |> nest(inner) |> append("$"))
  end

  defp scan(<<c, rest::binary>>, state) when c in [?;, ?&, ?|, ?(, ?)],
    do: scan(rest, state |> finish_word() |> finish_command())

  defp scan(<<c::utf8, rest::binary>>, state), do: scan(rest, append(state, <<c::utf8>>))
  # Invalid UTF-8: one byte at a time, kept as it is.
  defp scan(<<c, rest::binary>>, state), do: scan(rest, append(state, <<c>>))

  defp single(rest, state) do
    {text, rest} = until(rest, ?', [])
    scan(rest, append(state, text))
  end

  defp double(rest, state) do
    {text, nested, rest} = double_quoted(rest, [], [])
    state = Enum.reduce(nested, state, &nest(&2, &1))
    scan(rest, append(state, text))
  end

  defp double_quoted(<<>>, acc, nested), do: {done(acc), nested, ""}
  defp double_quoted(<<"\"", rest::binary>>, acc, nested), do: {done(acc), nested, rest}

  defp double_quoted(<<"\\", c, rest::binary>>, acc, nested) when c in [?", ?\\, ?$, ?`],
    do: double_quoted(rest, [<<c>> | acc], nested)

  defp double_quoted(<<"$(", rest::binary>>, acc, nested) do
    {inner, rest} = balanced(rest, 1, [])
    double_quoted(rest, ["$" | acc], [inner | nested])
  end

  defp double_quoted(<<"`", rest::binary>>, acc, nested) do
    {inner, rest} = until(rest, ?`, [])
    double_quoted(rest, ["$" | acc], [inner | nested])
  end

  defp double_quoted(<<c, rest::binary>>, acc, nested),
    do: double_quoted(rest, [<<c>> | acc], nested)

  defp until(<<>>, _stop, acc), do: {done(acc), ""}
  defp until(<<stop, rest::binary>>, stop, acc), do: {done(acc), rest}
  defp until(<<c, rest::binary>>, stop, acc), do: until(rest, stop, [<<c>> | acc])

  # The text up to the parenthesis closing a `$(` or `<(`, quotes skipped.
  defp balanced(<<>>, _depth, acc), do: {done(acc), ""}
  defp balanced(<<")", rest::binary>>, 1, acc), do: {done(acc), rest}
  defp balanced(<<")", rest::binary>>, depth, acc), do: balanced(rest, depth - 1, [")" | acc])
  defp balanced(<<"(", rest::binary>>, depth, acc), do: balanced(rest, depth + 1, ["(" | acc])

  defp balanced(<<q, rest::binary>>, depth, acc) when q in [?', ?"] do
    {text, rest} = until(rest, q, [])
    balanced(rest, depth, [<<q>> <> text <> <<q>> | acc])
  end

  defp balanced(<<c, rest::binary>>, depth, acc), do: balanced(rest, depth, [<<c>> | acc])

  defp done(acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp skip_line(rest) do
    case :binary.split(rest, "\n") do
      [_comment, rest] -> "\n" <> rest
      [_comment] -> ""
    end
  end

  # `> file`, `2>&1`, `>>log`, `<<< "text"`: the next word is a target,
  # not an argument. A file-descriptor number before the operator is
  # dropped with it.
  defp redirect(%{word: word} = state) do
    state = if word && digits?(word), do: %{state | word: nil}, else: finish_word(state)
    %{state | skip: true}
  end

  defp digits?(word), do: word |> IO.iodata_to_binary() |> String.match?(~r/\A[0-9]+\z/)

  # `<<EOF`, `<<-EOF`, `<<'EOF'`, `<<"EOF"`: the body after the line is
  # data, skipped when the line ends.
  defp heredoc(rest, state) do
    rest = rest |> String.trim_leading("-") |> String.trim_leading()
    {delimiter, rest} = delimiter(rest, [])
    scan(rest, %{state | heredocs: [delimiter | state.heredocs]})
  end

  defp delimiter(<<c, rest::binary>>, acc) when c in [?', ?"], do: delimiter(rest, acc)

  defp delimiter(<<c, _::binary>> = rest, acc) when c in [?\s, ?\t, ?\n, ?;, ?&, ?|, ?>, ?<],
    do: {done(acc), rest}

  defp delimiter(<<c, rest::binary>>, acc), do: delimiter(rest, [<<c>> | acc])
  defp delimiter(<<>>, acc), do: {done(acc), ""}

  defp skip_heredocs(rest, %{heredocs: []} = state), do: {rest, state}

  defp skip_heredocs(rest, %{heredocs: delimiters} = state) do
    rest = delimiters |> Enum.reverse() |> Enum.reduce(rest, &skip_body/2)
    {rest, %{state | heredocs: []}}
  end

  defp skip_body("", rest), do: rest

  defp skip_body(delimiter, rest) do
    case :binary.split(rest, "\n") do
      [line, rest] -> if terminator?(line, delimiter), do: rest, else: skip_body(delimiter, rest)
      [_last] -> ""
    end
  end

  defp terminator?(line, delimiter),
    do: line |> String.trim_leading("\t") |> String.trim_trailing() == delimiter

  defp append(%{word: nil} = state, text), do: %{state | word: [text]}
  defp append(%{word: word} = state, text), do: %{state | word: [word, text]}

  defp nest(state, ""), do: state
  defp nest(state, inner), do: %{state | nested: [inner | state.nested]}

  defp finish_word(%{word: nil} = state), do: state
  defp finish_word(%{skip: true} = state), do: %{state | word: nil, skip: false}

  defp finish_word(%{word: word, words: words} = state),
    do: %{state | word: nil, words: [IO.iodata_to_binary(word) | words]}

  defp finish_command(%{words: []} = state), do: %{state | skip: false}

  defp finish_command(%{words: words, commands: commands} = state),
    do: %{state | words: [], skip: false, commands: [Enum.reverse(words) | commands]}
end
