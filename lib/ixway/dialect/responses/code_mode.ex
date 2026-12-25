defmodule Ixway.Dialect.Responses.CodeMode do
  @moduledoc """
  The logical calls inside a Codex code-mode program, and the evidence its
  output gives about them (ADR-0285).

  Codex's `code_mode_host` exposes one freeform tool, `exec`, whose input is a
  JavaScript program. The program reaches every other tool — `exec_command`,
  `write_stdin`, MCP tools as `mcp__<server>__<tool>` — through a `tools`
  object, so the wire carries one `exec` call where the agent made several.
  This module recovers them without executing or fully parsing JavaScript:

    * `program/1` is a bounded lexer. It skips strings, comments and template
      literals, and records each `tools.<ident>(` and `tools["<name>"](` call
      with its **first argument**, when that argument is a static literal
      (object, array, string, number, boolean, null). The literal is decoded
      to the value a direct `function_call` would carry as JSON arguments, so
      `tools.exec_command({cmd: "make"})` and a direct `exec_command` call
      with `{"cmd":"make"}` digest equally.
    * Anything it cannot read statically — a computed name (`tools[name]`),
      `tools` passed around, a call inside a `${}` template — makes the
      program `complete?: false`. A dynamic argument records the call with
      an unknown input. A call in a loop is recorded once; a call in an
      untaken branch is recorded anyway.
    * `evidence/1` reads the output: the script status line Codex writes
      first, and, in order, each per-call status the *program chose to
      print* — `"exit_code": N` from a printed `exec_command` result,
      `Process exited with code N`, an MCP result's `"isError": bool`. A
      program that prints only `r.output` leaves no per-call evidence.
    * `attribute/3` turns both into error states under the rule that unknown
      abstains: a nested call is attributed only when the program is
      complete and the printed statuses are exactly one per call and all
      agree, since print order need not be call order.

  Pure and bounded: programs above 64 KiB are not scanned, at most 64 calls
  are recorded, and only the first 256 KiB of an output are searched.
  """

  @max_program_bytes 65_536
  @max_calls 64
  @max_output_bytes 262_144
  @max_depth 32

  @type call :: %{name: String.t(), input: {:ok, term()} | :dynamic}
  @type program :: %{calls: [call()], complete?: boolean()}
  @type status :: String.t()
  @type evidence :: %{status: status(), steps: [boolean()]}

  @doc """
  The tool calls a program states, or `nil` for a non-program input.
  """
  @spec program(source :: term()) :: program() | nil
  def program(source) when is_binary(source) and byte_size(source) <= @max_program_bytes do
    {calls, complete?} = scan(source, false, [], true)
    calls = Enum.reverse(calls)

    if length(calls) > @max_calls,
      do: %{calls: Enum.take(calls, @max_calls), complete?: false},
      else: %{calls: calls, complete?: complete?}
  end

  def program(source) when is_binary(source), do: %{calls: [], complete?: false}
  def program(_source), do: nil

  @statuses [
    {"Script completed", "completed"},
    {"Script failed", "failed"},
    {"Script running with cell ID ", "running"},
    {"Script terminated", "terminated"}
  ]

  @doc """
  The script status and printed per-call statuses of a code-mode output, or
  `nil` when the output does not start with a code-mode status line.
  """
  @spec evidence(output :: term()) :: evidence() | nil
  def evidence(output) do
    with [head | _rest] = parts <- text_parts(output),
         status when is_binary(status) <- status(head) do
      %{status: status, steps: parts |> Enum.join() |> bounded() |> steps()}
    else
      _other -> nil
    end
  end

  @doc """
  The `exec` call's error state and one error state per recorded call.

  `Script failed` is a failed `exec`. A completed script failed if any printed
  status says so, and succeeded only when the program was fully read and it
  either called nothing or every call it states is attributed a success.
  Everything else is `nil`: a running or terminated cell, an unreadable
  program, statuses that cannot be matched to calls.
  """
  @spec attribute(calls :: non_neg_integer(), complete? :: boolean(), evidence() | nil) ::
          {boolean() | nil, [boolean() | nil]}
  def attribute(calls, _complete?, nil), do: {nil, List.duplicate(nil, calls)}

  def attribute(calls, complete?, %{status: status, steps: steps}) do
    nested = nested(calls, complete?, steps)
    {exec(status, calls, complete?, steps, nested), nested}
  end

  defp nested(calls, true, [step | _rest] = steps) when length(steps) == calls do
    if Enum.all?(steps, &(&1 == step)),
      do: List.duplicate(step, calls),
      else: List.duplicate(nil, calls)
  end

  defp nested(calls, _complete?, _steps), do: List.duplicate(nil, calls)

  defp exec(status, _calls, complete?, steps, nested),
    do: exec_error(status, complete?, steps, nested)

  @doc """
  The `exec` call's error state from its script status, printed statuses and
  its calls' states, however those were learned: printed evidence here, or a
  harness's own report (ADR-0286). A failed nested call fails a completed
  script; every call known to have succeeded, in a fully read program,
  succeeds it.
  """
  @spec exec_error(status :: String.t() | nil, complete? :: boolean(), [boolean()], [
          boolean() | nil
        ]) :: boolean() | nil
  def exec_error("failed", _complete?, _steps, _nested), do: true

  def exec_error("completed", complete?, steps, nested) do
    cond do
      true in steps or true in nested -> true
      complete? and succeeded?(steps, nested) -> false
      true -> nil
    end
  end

  def exec_error(_status, _complete?, _steps, _nested), do: nil

  # A program that called nothing and printed no status, or whose every call
  # is known to have succeeded.
  defp succeeded?([], []), do: true
  defp succeeded?(_steps, []), do: false
  defp succeeded?(_steps, nested), do: Enum.all?(nested, &(&1 == false))

  defp text_parts(output) when is_binary(output), do: [output]

  defp text_parts(output) when is_list(output),
    do: for(%{"text" => text} when is_binary(text) <- output, do: text)

  defp text_parts(_output), do: []

  defp status(head) do
    Enum.find_value(@statuses, fn {prefix, status} ->
      if String.starts_with?(head, prefix) and status_end?(head, byte_size(prefix)),
        do: status
    end)
  end

  # A prefix is a status only where the line or a separator follows it:
  # "Script completed successfully" is not a format Codex writes.
  defp status_end?(head, size) when byte_size(head) == size, do: true

  defp status_end?(head, size),
    do: :binary.at(head, size) in [?\n, ?\r, ?:] or :binary.at(head, size - 1) == ?\s

  defp bounded(text) when byte_size(text) > @max_output_bytes,
    do: binary_part(text, 0, @max_output_bytes)

  defp bounded(text), do: text

  @step ~r/"exit_code"\s*:\s*(-?\d+)|Process exited with code (-?\d+)|"isError"\s*:\s*(true|false)/

  defp steps(text) do
    @step
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.flat_map(&(&1 |> step() |> List.wrap()))
  end

  defp step([code]) when code != "", do: String.to_integer(code) != 0
  defp step(["", code]) when code != "", do: String.to_integer(code) != 0
  defp step(["", "", flag]), do: flag == "true"
  defp step(_captures), do: nil

  # ---------------------------------------------------------------------------
  # Lexer. `dot?` is whether the previous significant token was `.`, so
  # `obj.tools.x()` is not mistaken for the host object.

  defp scan(<<>>, _dot?, calls, complete?), do: {calls, complete?}

  defp scan("//" <> rest, _dot?, calls, complete?),
    do: rest |> skip_line() |> scan(false, calls, complete?)

  defp scan("/*" <> rest, _dot?, calls, complete?),
    do: rest |> skip_block() |> scan(false, calls, complete?)

  defp scan(<<q, rest::binary>>, _dot?, calls, complete?) when q in [?", ?'] do
    {_string, rest} = string(rest, q, [])
    scan(rest, false, calls, complete?)
  end

  defp scan("`" <> rest, _dot?, calls, complete?) do
    {body, rest} = template(rest, [])
    # A call inside `${}` is not read; say so rather than miss it silently.
    scan(rest, false, calls, complete? and not String.contains?(body, "tools"))
  end

  defp scan("." <> rest, _dot?, calls, complete?), do: scan(rest, true, calls, complete?)

  defp scan(<<c, _::binary>> = source, dot?, calls, complete?)
       when c in ?a..?z or c in ?A..?Z or c in [?_, ?$] do
    {ident, rest} = identifier(source)

    case {ident, dot?} do
      {"tools", false} -> host_call(rest, calls, complete?)
      _other -> scan(rest, false, calls, complete?)
    end
  end

  defp scan(<<c, rest::binary>>, dot?, calls, complete?) when c in [?\s, ?\t, ?\n, ?\r],
    do: scan(rest, dot?, calls, complete?)

  defp scan(<<_c, rest::binary>>, _dot?, calls, complete?),
    do: scan(rest, false, calls, complete?)

  defp host_call(source, calls, complete?) do
    case callee(skip_ws(source)) do
      {:ok, name, "(" <> args} ->
        {input, rest} = first_argument(args)
        scan(rest, false, [%{name: name, input: input} | calls], complete?)

      # An object key spelled `tools`, not the host object.
      :key ->
        scan(source, false, calls, complete?)

      :error ->
        scan(source, false, calls, false)
    end
  end

  defp callee("." <> rest) do
    case rest |> skip_ws() |> identifier() do
      {"", _rest} -> :error
      {name, rest} -> {:ok, name, skip_ws(rest)}
    end
  end

  defp callee("[" <> rest) do
    with <<q, rest::binary>> when q in [?", ?'] <- skip_ws(rest),
         {name, rest} when name != "" <- string(rest, q, []),
         "]" <> rest <- skip_ws(rest) do
      {:ok, name, skip_ws(rest)}
    else
      _other -> :error
    end
  end

  defp callee(":" <> _rest), do: :key
  defp callee(_source), do: :error

  # The literal, and where scanning resumes: after it when it was read, at the
  # argument list otherwise, so calls nested in a dynamic argument are seen.
  defp first_argument(args) do
    case args |> skip_ws() do
      ")" <> rest ->
        {{:ok, %{}}, rest}

      source ->
        with {:ok, value, rest} <- literal(source, 0),
             <<c, _::binary>> = rest when c in [?,, ?)] <- skip_ws(rest) do
          {{:ok, value}, rest}
        else
          _dynamic -> {:dynamic, args}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Static literals, decoded to the JSON value a direct call would carry.

  defp literal(_source, depth) when depth > @max_depth, do: :error

  defp literal("{" <> rest, depth), do: object(skip_ws(rest), depth, %{})
  defp literal("[" <> rest, depth), do: array(skip_ws(rest), depth, [])

  defp literal(<<q, rest::binary>>, _depth) when q in [?", ?'] do
    {value, rest} = string(rest, q, [])
    {:ok, value, rest}
  end

  defp literal("`" <> rest, _depth) do
    case template(rest, []) do
      {body, rest} ->
        if String.contains?(body, "${"), do: :error, else: {:ok, unescape(body), rest}
    end
  end

  defp literal("true" <> rest, _depth), do: keyword(rest, true)
  defp literal("false" <> rest, _depth), do: keyword(rest, false)
  defp literal("null" <> rest, _depth), do: keyword(rest, nil)
  defp literal(source, _depth), do: number(source)

  defp keyword(<<c, _::binary>>, _value)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in [?_, ?$],
       do: :error

  defp keyword(rest, value), do: {:ok, value, rest}

  defp number(source) do
    case Regex.run(~r/\A-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?/, source) do
      [text] ->
        rest = binary_part(source, byte_size(text), byte_size(source) - byte_size(text))

        case {Jason.decode(text), rest} do
          {_decoded, <<c, _::binary>>} when c in ?a..?z or c in ?A..?Z or c in [?_, ?$, ?.] ->
            :error

          {{:ok, value}, rest} ->
            {:ok, value, rest}

          _other ->
            :error
        end

      nil ->
        :error
    end
  end

  defp object("}" <> rest, _depth, acc), do: {:ok, acc, rest}

  defp object(source, depth, acc) do
    with {:ok, key, rest} <- key(source),
         ":" <> rest <- skip_ws(rest),
         {:ok, value, rest} <- rest |> skip_ws() |> literal(depth + 1) do
      case skip_ws(rest) do
        "," <> rest -> object(skip_ws(rest), depth, Map.put(acc, key, value))
        "}" <> rest -> {:ok, Map.put(acc, key, value), rest}
        _other -> :error
      end
    else
      _other -> :error
    end
  end

  defp key(<<q, rest::binary>>) when q in [?", ?'] do
    {key, rest} = string(rest, q, [])
    {:ok, key, rest}
  end

  defp key(source) do
    case identifier(source) do
      {"", _rest} -> :error
      {key, rest} -> {:ok, key, rest}
    end
  end

  defp array("]" <> rest, _depth, acc), do: {:ok, Enum.reverse(acc), rest}

  defp array(source, depth, acc) do
    with {:ok, value, rest} <- literal(source, depth + 1) do
      case skip_ws(rest) do
        "," <> rest -> array(skip_ws(rest), depth, [value | acc])
        "]" <> rest -> {:ok, Enum.reverse([value | acc]), rest}
        _other -> :error
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Lexical pieces.

  defp identifier(source), do: identifier(source, [])

  defp identifier(<<c, rest::binary>>, acc)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in [?_, ?$],
       do: identifier(rest, [c | acc])

  defp identifier(rest, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp skip_ws(<<c, rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r], do: skip_ws(rest)
  defp skip_ws("//" <> rest), do: rest |> skip_line() |> skip_ws()
  defp skip_ws("/*" <> rest), do: rest |> skip_block() |> skip_ws()
  defp skip_ws(rest), do: rest

  defp skip_line(source) do
    case :binary.split(source, "\n") do
      [_line, rest] -> rest
      [_line] -> ""
    end
  end

  defp skip_block(source) do
    case :binary.split(source, "*/") do
      [_comment, rest] -> rest
      [_comment] -> ""
    end
  end

  # A quoted string, decoded; an unterminated one runs to the end.
  defp string(<<>>, _q, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), ""}

  defp string(<<q, rest::binary>>, q, acc),
    do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp string("\\" <> rest, q, acc) do
    {char, rest} = escape(rest)
    string(rest, q, [char | acc])
  end

  defp string(<<c::utf8, rest::binary>>, q, acc), do: string(rest, q, [<<c::utf8>> | acc])
  defp string(<<c, rest::binary>>, q, acc), do: string(rest, q, [<<c>> | acc])

  # Template body, raw, up to the closing backtick.
  defp template(<<>>, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), ""}
  defp template("`" <> rest, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  defp template("\\" <> <<c, rest::binary>>, acc), do: template(rest, [<<?\\, c>> | acc])
  defp template(<<c, rest::binary>>, acc), do: template(rest, [<<c>> | acc])

  defp unescape(body) do
    {value, _rest} = string(body <> "`", ?`, [])
    value
  end

  defp escape("n" <> rest), do: {"\n", rest}
  defp escape("t" <> rest), do: {"\t", rest}
  defp escape("r" <> rest), do: {"\r", rest}
  defp escape("b" <> rest), do: {"\b", rest}
  defp escape("f" <> rest), do: {"\f", rest}
  defp escape("v" <> rest), do: {"\v", rest}
  defp escape("0" <> rest), do: {<<0>>, rest}
  defp escape("\n" <> rest), do: {"", rest}

  defp escape("u{" <> rest = source) do
    case unicode(source) do
      {:ok, code, rest} -> surrogate(code, rest)
      :error -> {"u{", rest}
    end
  end

  defp escape(<<"u", hex::binary-size(4), rest::binary>> = source) do
    case unicode(source) do
      {:ok, code, rest} -> surrogate(code, rest)
      :error -> {"u" <> hex, rest}
    end
  end

  defp escape(<<"x", hex::binary-size(2), rest::binary>>) do
    case hex_code(hex) do
      {code, ""} -> {<<code::utf8>>, rest}
      _other -> {"x" <> hex, rest}
    end
  end

  defp escape(<<c::utf8, rest::binary>>), do: {<<c::utf8>>, rest}
  defp escape(rest), do: {"", rest}

  # The code a Unicode escape names, in either spelling, after its backslash.
  defp unicode("u{" <> rest) do
    with [hex, rest] <- :binary.split(rest, "}"),
         {code, ""} when code <= 0x10FFFF <- hex_code(hex) do
      {:ok, code, rest}
    else
      _other -> :error
    end
  end

  defp unicode(<<"u", hex::binary-size(4), rest::binary>>) do
    case hex_code(hex) do
      {code, ""} -> {:ok, code, rest}
      _other -> :error
    end
  end

  defp unicode(_source), do: :error

  # Integer.parse/2 also accepts signs, which are invalid in an escape and
  # can produce a negative code point that cannot be encoded as UTF-8.
  defp hex_code(<<sign, _::binary>>) when sign in [?-, ?+], do: :error
  defp hex_code(hex), do: Integer.parse(hex, 16)

  # JavaScript joins adjacent halves whichever way each one is spelled. What
  # does not complete the pair is left to be read as its own escape.
  defp surrogate(high, "\\" <> escaped = source) when high in 0xD800..0xDBFF do
    case unicode(escaped) do
      {:ok, low, rest} when low in 0xDC00..0xDFFF ->
        {<<0x10000 + (high - 0xD800) * 0x400 + (low - 0xDC00)::utf8>>, rest}

      _other ->
        {"�", source}
    end
  end

  defp surrogate(code, rest) when code in 0xD800..0xDFFF, do: {"�", rest}
  defp surrogate(code, rest), do: {<<code::utf8>>, rest}
end
