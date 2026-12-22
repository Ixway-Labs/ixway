defmodule Ixway.Query.Text do
  @moduledoc """
  The typed form of a question (ADR-0068): a KQL-style filter and ES|QL-style
  pipe stages, read *into* `Ixway.Query.Spec` and written back out of one.

      requests since:7d | stats sum(cost_usd) as spend by time(day), model
      attributions bucket:tool_result and direction:input since:24h
        | stats sum(tokens) as tool_result_tokens by session
        | sort -tool_result_tokens | limit 10
      requests key:claude-code and stream:true since:7d
        | stats p50(ttft_ms), p95(ttft_ms), count() by model | sort -p95_ttft_ms

  The text has no path to execution of its own. `parse/1` builds the spec's
  wire map and hands it to `Spec.parse/1`, so every name is checked against
  `Ixway.Query.Model` by the same code the JSON form, the admin API and Ask
  go through, and nothing typed here reaches SQL as a string. What this
  module adds is syntax, and a `span` on every problem so the text box can
  point at the characters it concerns.

  ## The grammar

      query     := entity [condition] { "|" stage }
      condition := or ;  or := and { "or" and } ;  and := not { ["and"] not }
      not       := "not" not | "(" or ")" | clause
      stage     := "where" condition
                 | "stats" [agg { "," agg }] ["by" group { "," group }]
                 | "sort" col { "," col } | "limit" n | "shape" name | "bins" n

  `and` may be left out (`model:a stream:true`), and binds tighter than
  `or`. Keywords are case-insensitive. A value with spaces or any of
  `( ) [ ] { } | , " *` is double-quoted, with `\\` escaping the next
  character.

  | Text                      | Filter leaf                   |
  |---------------------------|-------------------------------|
  | `model:x`, `model: x`     | `eq`                          |
  | `not model:x`             | `neq` (Filter folds the `not`) |
  | `model:(a or b)`          | `in`; `not …` is `nin`        |
  | `ttft_ms > 500`, `ttft_ms:>500` (also `>=`, `<`, `<=`) | `gt`, `gte`, `lt`, `lte` |
  | `cost_usd:[0.1 TO 2]`, `[0.1 TO *]` | `between`, inclusive; `*` is an open side |
  | `model:claude*`           | `starts_with`                 |
  | `summary:*retry*`         | `contains`                    |
  | `model:*`                 | `exists true`; `not model:*` is `exists false` |
  | `since:7d`, `since:today` | `time_range.last` — every `Spec.last_presets/0` spelling and window name |
  | `since:<ISO-8601> until:<ISO-8601>` | an absolute `time_range` |

  A `*` inside quotes is a literal; wildcards may also wrap a quoted value
  (`summary:*"two words"*`). A field joined through the model is written
  `join.field` (`session.user`), as in the JSON form.

  The stages spell the rest of the spec: `stats agg(measure) [as alias]`
  with `count()` and `error_rate()` taking no measure (`count(*)` is read as
  `count()`), `by` naming fields and `time(grain)`; `sort col` is ascending
  and `sort -col` (or `col desc`) descending; `limit`, `shape` and `bins`
  are the spec keys of the same names. `| where` is a second place to write
  a condition, and-ed with the first.

  ## Where the design was silent

  Each of these keeps the spec's existing meaning rather than inventing one:

    * **A time bound is not a condition.** `since:`/`until:` written
      outside every parenthesis bound the whole query wherever they stand —
      `model:a or model:b since:7d` is both models over the week, not
      `model:a or (model:b and the week)` as `and`'s precedence would
      read it. Inside parentheses, or negated, one is refused.
    * **No default window here.** A query without `since:` has no
      `time_range`; the planner already defaults a ledger-grain entity to
      the last week and says so. The text agrees with the JSON form.
    * **No ends-with.** `model:*sonnet` is refused rather than read as
      `contains` — no field has an ends-with operator, and matching more
      than was asked is a silent widening.
    * **No implicit `contains` on prose.** `summary:retry` is refused with
      the forms the field accepts, rather than quietly meaning "anywhere in"
      on prose and "exactly" everywhere else.
    * **`| where` may not follow `| stats`.** There is no filter over
      aggregated rows in the spec (no `HAVING`); a stage that reads as one
      is refused rather than applied to the unaggregated rows.
    * **One stage of each kind** but `where`; a second `| limit` is an
      error, not a silent overwrite.
    * **Double quotes only.** An apostrophe is part of a word (`don't`).

  ## Both directions

  `to_text/1` writes the canonical text of any spec — every spec has one,
  and `parse(to_text(spec)) == {:ok, spec}` is a property of the suite — so
  the explorer's builder and text box re-render from the one AST.
  `complete/3` offers what may come next at a cursor, from the same model.

  Offsets are characters (codepoints), stop exclusive.
  """

  alias Ixway.Query.{Filter, Model, Problem, Spec}
  alias Ixway.Query.Model.Surface
  alias Ixway.Query.Text.Compiler

  @type span :: Problem.span()
  @type positions :: %{optional(String.t()) => span()}
  @type item :: %{value: String.t(), label: String.t(), kind: atom(), detail: String.t()}
  @type completion :: %{from: non_neg_integer(), to: non_neg_integer(), items: [item()]}

  @spaces [?\s, ?\t, ?\n, ?\r, ?\f, ?\v]
  @punct %{
    ?( => :lparen,
    ?) => :rparen,
    ?[ => :lbracket,
    ?] => :rbracket,
    ?{ => :lbrace,
    ?} => :rbrace,
    ?| => :pipe,
    ?, => :comma
  }
  @stages ~w(where stats sort limit shape bins)
  @keywords ~w(and or not to)
  @comparisons [{">=", :gte}, {"<=", :lte}, {">", :gt}, {"<", :lt}]
  @window_text %{hour: "1h", day: "24h", week: "7d", month: "30d", quarter: "90d"}
  @max_items 50

  ## Parsing

  @doc """
  A spec from a typed query, or every problem found — each with a `span`
  into the text where one can be named.
  """
  @spec parse(text :: String.t()) :: {:ok, Spec.t()} | {:error, [Problem.t()]}
  def parse(text) do
    case parse_with_positions(text) do
      {:ok, spec, _positions} -> {:ok, spec}
      {:error, problems} -> {:error, problems}
    end
  end

  @doc """
  `parse/1`, keeping where each part of the spec was written: a map from a
  wire path (`from`, `where.and[1].model`, `aggregate[0]`, `time_range`) to
  its span. `locate/2` uses it to point a later problem — the planner's —
  back into the text.
  """
  @spec parse_with_positions(text :: String.t()) ::
          {:ok, Spec.t(), positions()} | {:error, [Problem.t()]}
  def parse_with_positions(text) when is_binary(text) do
    with :ok <- valid_utf8(text),
         {:ok, tokens} <- tokenize(text),
         {:ok, query} <- read(tokens, chars(text)) do
      Compiler.validate(query)
    end
  end

  def parse_with_positions(_other),
    do: {:error, [Problem.new("text", "a query is text", {0, 0})]}

  @doc """
  Gives each problem without a span the span of the part of the text its
  path names — exactly, or through the nearest enclosing path.
  """
  @spec locate(problems :: [Problem.t()], positions :: positions()) :: [Problem.t()]
  defdelegate locate(problems, positions), to: Compiler

  defp valid_utf8(text) do
    if String.valid?(text),
      do: :ok,
      else: {:error, [Problem.new("text", "the query is not valid UTF-8", {0, 0})]}
  end

  ## Lexing — tokens are {type, text, start, stop}

  defp tokenize(text), do: lex(text, 0, [])

  defp lex(<<>>, _pos, acc), do: {:ok, Enum.reverse(acc)}
  defp lex(<<c::utf8, rest::binary>>, pos, acc) when c in @spaces, do: lex(rest, pos + 1, acc)
  defp lex(<<?", rest::binary>>, pos, acc), do: lex_string(rest, pos + 1, pos, [], acc)

  defp lex(<<c::utf8, rest::binary>>, pos, acc) when is_map_key(@punct, c),
    do: lex(rest, pos + 1, [{@punct[c], <<c::utf8>>, pos, pos + 1} | acc])

  defp lex(bin, pos, acc), do: lex_word(bin, pos, pos, [], acc)

  defp lex_word(<<c::utf8, rest::binary>> = bin, start, pos, chars, acc) do
    if c in @spaces or c == ?" or is_map_key(@punct, c),
      do: lex(bin, pos, [word(chars, start, pos) | acc]),
      else: lex_word(rest, start, pos + 1, [c | chars], acc)
  end

  defp lex_word(<<>>, start, pos, chars, acc), do: lex(<<>>, pos, [word(chars, start, pos) | acc])

  defp word(chars, start, stop),
    do: {:word, chars |> Enum.reverse() |> List.to_string(), start, stop}

  defp lex_string(<<?\\, c::utf8, rest::binary>>, pos, start, chars, acc),
    do: lex_string(rest, pos + 2, start, [c | chars], acc)

  defp lex_string(<<?", rest::binary>>, pos, start, chars, acc) do
    string = chars |> Enum.reverse() |> List.to_string()
    lex(rest, pos + 1, [{:string, string, start, pos + 1} | acc])
  end

  defp lex_string(<<c::utf8, rest::binary>>, pos, start, chars, acc),
    do: lex_string(rest, pos + 1, start, [c | chars], acc)

  defp lex_string(<<>>, pos, start, _chars, _acc),
    do:
      {:error,
       [Problem.new("text", "this quoted value is never closed; end it with \"", {start, pos})]}

  ## Reading tokens into a query
  #
  # A syntax error is thrown from wherever it is found and caught once in
  # `read/2`: the grammar is recursive, and threading an error tuple through
  # every level would bury the grammar under the plumbing.

  defp read(tokens, length) do
    {:ok, read_query(tokens, length)}
  catch
    {:syntax, %Problem{} = problem} -> {:error, [problem]}
  end

  @spec syntax!(span :: Problem.span(), message :: String.t()) :: no_return()
  defp syntax!(span, message), do: throw({:syntax, Problem.new("text", message, span)})

  defp read_query([], length),
    do: syntax!({0, length}, "a query starts with what it asks about: " <> entity_names())

  defp read_query([{:word, entity, s, e} | rest], length) do
    {head, rest} = Enum.split_while(rest, &(elem(&1, 0) != :pipe))
    {head, head_ranges} = read_condition(head, length)
    stages = read_stages(rest, length, [])
    check_stage_order(stages)

    wheres = for {:where, {node, ranges}, _span} <- stages, do: {node, ranges}

    condition =
      [head | Enum.map(wheres, &elem(&1, 0))]
      |> Enum.reject(&is_nil/1)
      |> branch(:and)
      |> flatten()

    refuse_nested_range(condition)

    %{
      entity: {entity, {s, e}},
      where: condition,
      range: read_range_leaves(head_ranges ++ Enum.flat_map(wheres, &elem(&1, 1))),
      stages: Enum.reject(stages, &match?({:where, _payload, _span}, &1))
    }
  end

  defp read_query([token | _rest], _length),
    do:
      syntax!(
        span(token),
        "a query starts with what it asks about, such as requests: " <> entity_names()
      )

  # A condition, with its top-level `since:`/`until:` lifted out first — the
  # head's, or a `| where` stage's. What is left may be nothing: a query
  # bounded in time and narrowed by nothing else.
  defp read_condition(tokens, length) do
    case hoist_ranges(tokens) do
      {[], ranges} ->
        {nil, ranges}

      {tokens, ranges} ->
        case read_or(tokens, length) do
          {node, []} -> {node, ranges}
          {_node, [token | _]} -> syntax!(span(token), "unexpected #{text(token)} here")
        end
    end
  end

  ## Time bounds
  #
  # A time bound is never a condition, so the expression grammar never sees
  # one written at the top level: `and` binds tighter than `or`, and read as
  # conditions `model:a or model:b since:7d` would bound only `model:b`.
  # Each `since:`/`until:` outside every bracket is lifted out of the tokens
  # with the one connector that joined it (`drop_connector/2`) and becomes
  # the time range wherever it was written. Inside
  # parentheses it is refused by `refuse_nested_range/1`, and under a `not`
  # here: neither has a meaning a time range could take.

  defp hoist_ranges(tokens), do: hoist(tokens, 0, [], [])

  defp hoist([], _depth, kept, ranges), do: {Enum.reverse(kept), Enum.reverse(ranges)}

  defp hoist([{type, _, _, _} = token | rest], depth, kept, ranges)
       when type in [:lparen, :lbracket, :lbrace],
       do: hoist(rest, depth + 1, [token | kept], ranges)

  defp hoist([{type, _, _, _} = token | rest], depth, kept, ranges)
       when type in [:rparen, :rbracket, :rbrace],
       do: hoist(rest, max(depth - 1, 0), [token | kept], ranges)

  defp hoist([{:word, word, _, _} = token | rest], 0, kept, ranges) do
    if range_word?(word, rest) and not value_position?(kept) do
      {leaf, rest} = read_clause(token, rest)
      if negated?(kept), do: negated_range!(leaf)
      {kept, rest} = drop_connector(kept, rest)
      hoist(rest, 0, kept, [leaf | ranges])
    else
      hoist(rest, 0, [token | kept], ranges)
    end
  end

  defp hoist([token | rest], depth, kept, ranges), do: hoist(rest, depth, [token | kept], ranges)

  # `since:7d`, `since:>x` (refused later, with its reason), or `since` with
  # its separator in the next word (`since : 7d`).
  defp range_word?(word, rest) do
    case :binary.match(word, [":", "<", ">", "="]) do
      {at, 1} -> binary_part(word, 0, at) in ["since", "until"]
      :nomatch -> word in ["since", "until"] and separator_next?(rest)
    end
  end

  defp separator_next?([{:word, next, _, _} | _]), do: String.starts_with?(next, [":", "<", ">"])
  defp separator_next?(_rest), do: false

  # After `model:` or `ttft >` the next word is that clause's value, even
  # when it reads `since:7d`.
  defp value_position?([{:word, previous, _, _} | _]),
    do: String.ends_with?(previous, ":") or previous in ["<", ">", "<=", ">="]

  defp value_position?(_kept), do: false

  defp negated?([previous | _]), do: keyword?(previous, "not")
  defp negated?([]), do: false

  @spec negated_range!(leaf :: tuple()) :: no_return()
  defp negated_range!({:leaf, name, _, _, _, span}),
    do: syntax!(span, "#{name}: bounds the whole query and cannot be negated; drop the not")

  # Which connector joined the bound to the rest. Between two, the `and`:
  # it bound tighter, so `a or since:7d and b` is `a or b`. A connector only
  # before it goes. One only after it joined it to something only when the
  # bound opened the expression (`since:7d and a`); after a condition it
  # joins that condition to the next (`a since:7d or b` is `a or b`).
  defp drop_connector(kept, rest) do
    before = connector(List.first(kept))
    next = connector(List.first(rest))

    case {before, next} do
      {"or", "and"} -> {kept, tl(rest)}
      {nil, _next} when next != nil and kept == [] -> {kept, tl(rest)}
      {nil, _next} -> {kept, rest}
      {_before, _next} -> {tl(kept), rest}
    end
  end

  defp connector({:word, word, _, _}) do
    case String.downcase(word) do
      connector when connector in ["and", "or"] -> connector
      _condition -> nil
    end
  end

  defp connector(_token), do: nil

  ## Conditions

  defp read_or(tokens, length) do
    {first, rest} = read_and(tokens, length)
    read_or_more([first], rest, length)
  end

  defp read_or_more(nodes, [token | rest] = tokens, length) do
    if keyword?(token, "or") do
      if rest == [], do: syntax!(span(token), "or needs a condition after it")
      {node, rest} = read_and(rest, length)
      read_or_more([node | nodes], rest, length)
    else
      {nodes |> Enum.reverse() |> branch(:or), tokens}
    end
  end

  defp read_or_more(nodes, [], _length), do: {nodes |> Enum.reverse() |> branch(:or), []}

  defp read_and(tokens, length) do
    {first, rest} = read_not(tokens, length)
    read_and_more([first], rest, length)
  end

  defp read_and_more(nodes, tokens, length) do
    case tokens do
      [{type, _, _, _} | _] when type in [:pipe, :rparen] ->
        {nodes |> Enum.reverse() |> branch(:and), tokens}

      [] ->
        {nodes |> Enum.reverse() |> branch(:and), []}

      [token | rest] ->
        read_and_next(nodes, token, rest, tokens, length)
    end
  end

  defp read_and_next(nodes, token, rest, tokens, length) do
    cond do
      keyword?(token, "or") ->
        {nodes |> Enum.reverse() |> branch(:and), tokens}

      keyword?(token, "and") ->
        if rest == [], do: syntax!(span(token), "and needs a condition after it")
        {node, rest} = read_not(rest, length)
        read_and_more([node | nodes], rest, length)

      true ->
        {node, rest} = read_not(tokens, length)
        read_and_more([node | nodes], rest, length)
    end
  end

  defp read_not([token | rest], length) do
    if keyword?(token, "not") do
      if rest == [], do: syntax!(span(token), "not needs a condition after it")
      {node, rest} = read_not(rest, length)
      {{:not, node, {start(token), stop(node)}}, rest}
    else
      read_primary([token | rest], length)
    end
  end

  defp read_not([], length), do: syntax!({length, length}, "a condition is missing here")

  defp read_primary([{:lparen, _, s, e} | rest], length) do
    case rest do
      [{:rparen, _, _, stop} | _] ->
        syntax!({s, stop}, "these parentheses hold no condition")

      _other ->
        {node, rest} = read_or(rest, length)

        case rest do
          [{:rparen, _, _, _} | rest] -> {node, rest}
          _unclosed -> syntax!({s, e}, "this ( is never closed")
        end
    end
  end

  defp read_primary([{:word, word, _, _} = token | rest], _length) do
    if String.downcase(word) in ["and", "or"],
      do: syntax!(span(token), "#{word} needs a condition before it"),
      else: read_clause(token, rest)
  end

  defp read_primary([token | _rest], _length),
    do: syntax!(span(token), "a condition such as model:claude was expected, not #{text(token)}")

  ## One clause: `field:value`, `field > value`, …

  defp read_clause({:word, word, s, e} = token, rest) do
    case :binary.match(word, [":", "<", ">", "="]) do
      {at, 1} ->
        field = binary_part(word, 0, at)
        tail = binary_part(word, at, byte_size(word) - at)
        if field == "", do: syntax!(span(token), "a condition starts with a field name")
        field_stop = s + chars(field)
        read_separator(tail, {field, {s, field_stop}}, {s, e}, rest)

      :nomatch ->
        read_spaced_clause(token, rest)
    end
  end

  # `field >= 5`, `field : value` — the separator is the next word.
  defp read_spaced_clause({:word, field, s, e} = token, [{:word, next, _, ne} | rest]) do
    if String.starts_with?(next, [":", "<", ">", "="]),
      do: read_separator(next, {field, {s, e}}, {s, ne}, rest),
      else: not_a_clause!(token)
  end

  defp read_spaced_clause(token, _rest), do: not_a_clause!(token)

  @spec not_a_clause!(token :: tuple()) :: no_return()
  defp not_a_clause!({:word, word, _, _} = token),
    do:
      syntax!(
        span(token),
        "#{word} is not a condition; write field:value (there is no free-text search)"
      )

  defp read_separator(":" <> value, field, span, rest) do
    if String.starts_with?(value, ["<", ">"]),
      do: read_comparison(value, field, span, rest),
      else: read_colon_value(value, field, span, rest)
  end

  defp read_separator("=" <> _tail, _field, span, _rest),
    do: syntax!(span, "write field:value for equality, not =")

  defp read_separator(tail, field, span, rest), do: read_comparison(tail, field, span, rest)

  defp read_comparison(tail, {name, _} = field, {s, e}, rest) do
    {symbol, op} =
      Enum.find(@comparisons, fn {symbol, _op} -> String.starts_with?(tail, symbol) end)

    value = String.replace_prefix(tail, symbol, "")

    {value, stop, rest} =
      case {value, rest} do
        {"", [{type, next, _, ne} | rest]} when type in [:word, :string] -> {next, ne, rest}
        {"", _rest} -> syntax!({s, e}, "#{name} #{symbol} needs a value")
        {value, rest} -> {value, e, rest}
      end

    if value == "*", do: syntax!({s, stop}, "#{name} #{symbol} * compares with nothing")
    {leaf(field, op, value, {s, stop}), rest}
  end

  # `field:value` — the value is the rest of the word, or the next token
  # when the colon ends the word (`field: x`, `field:"x"`, `field:(…)`).
  defp read_colon_value("", {name, _} = field, {s, e}, rest) do
    case rest do
      [{:lparen, _, ls, le} | rest] -> read_list(rest, field, {s, ls, le}, [])
      [{:lbracket, _, _, _} | rest] -> read_range(rest, field, s)
      [{:lbrace, _, _, _} = token | _] -> exclusive_range!(token)
      [{:string, value, _, se} | rest] -> read_quoted(value, false, field, s, se, rest)
      [{:word, value, _, we} | rest] -> {bare_leaf(value, field, {s, we}), rest}
      _other -> syntax!({s, e}, "#{name}: needs a value")
    end
  end

  defp read_colon_value("*", field, {s, e}, [{:string, value, e, se} | rest]),
    do: read_quoted(value, true, field, s, se, rest)

  defp read_colon_value(value, field, {s, e}, rest), do: {bare_leaf(value, field, {s, e}), rest}

  defp read_quoted(value, lead?, field, s, stop, rest) do
    {trail?, stop, rest} =
      case rest do
        [{:word, "*", ^stop, we} | rest] -> {true, we, rest}
        [{:word, "*" <> _, ^stop, _} = token | _] -> mid_wildcard!(span(token))
        rest -> {false, stop, rest}
      end

    op = wildcard_op(lead?, trail?, {s, stop})
    {leaf(field, op, value, {s, stop}), rest}
  end

  defp bare_leaf("*", field, span), do: leaf(field, :exists, true, span)

  defp bare_leaf(value, field, span) do
    lead? = String.starts_with?(value, "*")
    trail? = String.ends_with?(value, "*")
    core = value |> strip(lead?, :leading) |> strip(trail?, :trailing)

    if core == "" or String.contains?(core, "*"), do: mid_wildcard!(span)
    leaf(field, wildcard_op(lead?, trail?, span), core, span)
  end

  defp strip(value, false, _side), do: value
  defp strip(value, true, :leading), do: binary_part(value, 1, byte_size(value) - 1)
  defp strip(value, true, :trailing), do: binary_part(value, 0, byte_size(value) - 1)

  defp wildcard_op(false, false, _span), do: :eq
  defp wildcard_op(true, true, _span), do: :contains
  defp wildcard_op(false, true, _span), do: :starts_with

  defp wildcard_op(true, false, span),
    do:
      syntax!(
        span,
        "a leading * alone would mean ends-with, which no field supports; " <>
          "write *text* to match anywhere"
      )

  @spec mid_wildcard!(span :: Problem.span()) :: no_return()
  defp mid_wildcard!(span),
    do:
      syntax!(
        span,
        "a * may only lead or trail a value; quote the value to match a literal *"
      )

  @spec exclusive_range!(token :: tuple()) :: no_return()
  defp exclusive_range!(token),
    do: syntax!(span(token), "a range is inclusive and written [low TO high]")

  # `field:(a or b, c)` — `or` or a comma between exact values.
  defp read_list([{:rparen, _, _, e} | rest], field, {s, _ls, _le}, values),
    do: {leaf(field, :in, Enum.reverse(values), {s, e}), rest}

  defp read_list([{type, value, vs, ve} | rest], field, open, values)
       when type in [:word, :string] do
    if type == :word and String.contains?(value, "*"),
      do:
        syntax!(
          {vs, ve},
          "values in ( ) are compared exactly; quote a literal * or write one clause per wildcard"
        )

    read_list_separator(rest, field, open, [value | values])
  end

  defp read_list(_tokens, _field, {_s, ls, le}, _values),
    do: syntax!({ls, le}, "this ( holds values separated by or, and is closed with )")

  defp read_list_separator([{:rparen, _, _, _} | _] = rest, field, open, values),
    do: read_list(rest, field, open, values)

  defp read_list_separator([{:comma, _, _, _} | rest], field, open, values),
    do: read_list(rest, field, open, values)

  defp read_list_separator([token | rest], field, {_s, ls, le} = open, values) do
    cond do
      keyword?(token, "or") ->
        read_list(rest, field, open, values)

      keyword?(token, "and") ->
        syntax!(span(token), "a field holds one value, so (a and b) never matches; use or")

      true ->
        syntax!({ls, le}, "this ( holds values separated by or, and is closed with )")
    end
  end

  defp read_list_separator([], _field, {_s, ls, le}, _values),
    do: syntax!({ls, le}, "this ( is never closed")

  # `field:[low TO high]`, `*` for an open side.
  defp read_range(tokens, field, s) do
    with [{lt, low, _, _}, to, {ht, high, _, _}, {:rbracket, _, _, e} | rest]
         when lt in [:word, :string] and ht in [:word, :string] <- tokens,
         true <- keyword?(to, "to") do
      bounds = {bound(lt, low), bound(ht, high)}
      if bounds == {nil, nil}, do: syntax!({s, e}, "a range needs at least one bound")
      {leaf(field, :between, bounds, {s, e}), rest}
    else
      _other -> range_error!(tokens, s)
    end
  end

  @spec range_error!(tokens :: [tuple()], start :: non_neg_integer()) :: no_return()
  defp range_error!(tokens, s) do
    case Enum.find(tokens, &(elem(&1, 0) in [:rbrace, :rbracket, :pipe])) do
      {:rbrace, _, _, _} = token -> exclusive_range!(token)
      {_type, _, _, e} -> syntax!({s, e}, "a range is written [low TO high]")
      nil -> syntax!({s, s + 1}, "this [ is never closed; a range is written [low TO high]")
    end
  end

  defp bound(:word, "*"), do: nil
  defp bound(_type, value), do: value

  defp leaf({name, field_span}, op, value, span), do: {:leaf, name, field_span, op, value, span}

  ## Stages

  defp read_stages([], _length, acc), do: Enum.reverse(acc)

  defp read_stages([{:pipe, _, s, e} | rest], length, acc) do
    case rest do
      [{:word, name, ks, ke} | body] ->
        stage = String.downcase(name)

        if stage not in @stages,
          do: syntax!({ks, ke}, "unknown stage #{name}; one of " <> Enum.join(@stages, ", "))

        {body, rest} = Enum.split_while(body, &(elem(&1, 0) != :pipe))
        read_stages(rest, length, [read_stage(stage, body, {ks, ke}, length) | acc])

      _other ->
        syntax!({s, e}, "a | is followed by a stage: " <> Enum.join(@stages, ", "))
    end
  end

  defp read_stage("where", [], span, _length), do: syntax!(span, "| where needs a condition")

  defp read_stage("where", body, span, length),
    do: {:where, read_condition(body, length), span}

  defp read_stage("stats", [], span, _length),
    do: syntax!(span, "| stats needs an aggregation such as count(), a by, or both")

  defp read_stage("stats", body, span, _length), do: {:stats, read_stats(body), span}
  defp read_stage("sort", [], span, _length), do: syntax!(span, "| sort needs a column")
  defp read_stage("sort", body, span, _length), do: {:sort, read_sort(body, []), span}

  defp read_stage(stage, [{type, value, _, _}], span, _length)
       when stage in ~w(limit shape bins) and type in [:word, :string],
       do: {String.to_existing_atom(stage), value, span}

  defp read_stage("shape", _body, span, _length),
    do: syntax!(span, "| shape takes one shape: " <> Enum.join(Spec.shapes(), ", "))

  defp read_stage(stage, _body, span, _length), do: syntax!(span, "| #{stage} takes one number")

  defp check_stage_order(stages) do
    Enum.reduce(stages, MapSet.new(), fn {kind, _payload, span}, seen ->
      cond do
        kind == :where and MapSet.member?(seen, :stats) ->
          syntax!(
            span,
            "| where must come before | stats; there is no filter over aggregated rows"
          )

        kind != :where and MapSet.member?(seen, kind) ->
          syntax!(span, "a query has one | #{kind}")

        true ->
          MapSet.put(seen, kind)
      end
    end)
  end

  # `stats agg(measure) [as alias], … [by key, time(grain), …]`
  defp read_stats(tokens) do
    {aggs, rest} = read_aggs(tokens, [])

    groups =
      case rest do
        [] ->
          []

        [token | groups] ->
          if not keyword?(token, "by"),
            do: syntax!(span(token), "expected , or by after an aggregation")

          if groups == [], do: syntax!(span(token), "by needs a field or time(grain)")
          read_groups(groups, [])
      end

    %{aggs: aggs, groups: groups, by: by_span(tokens)}
  end

  defp by_span(tokens) do
    case Enum.find(tokens, &keyword?(&1, "by")) do
      nil -> nil
      token -> span(token)
    end
  end

  defp read_aggs([token | _] = tokens, acc) do
    if keyword?(token, "by"),
      do: {Enum.reverse(acc), tokens},
      else: read_agg(tokens, acc)
  end

  defp read_aggs([], acc), do: {Enum.reverse(acc), []}

  defp read_agg([{:word, name, s, _}, {:lparen, _, _, _} | rest] = tokens, acc) do
    {measure, rest} =
      case rest do
        [{:rparen, _, _, e} | rest] -> {{nil, e}, rest}
        [{:word, measure, _, _}, {:rparen, _, _, e} | rest] -> {{measure, e}, rest}
        _other -> syntax!(span(hd(tokens)), "an aggregation is written #{name}(measure)")
      end

    {measure, e} = measure
    {alias, stop, rest} = read_alias(rest, e)
    agg = %{name: String.downcase(name), measure: measure, as: alias, span: {s, stop}}

    case rest do
      [{:comma, _, _, _} = comma | rest] ->
        if rest == [], do: syntax!(span(comma), "a comma needs an aggregation after it")
        read_aggs(rest, [agg | acc])

      rest ->
        {Enum.reverse([agg | acc]), rest}
    end
  end

  defp read_agg([token | _rest], _acc),
    do:
      syntax!(
        span(token),
        "an aggregation is written agg(measure), such as sum(cost_usd) or count()"
      )

  defp read_alias([as, {:word, alias, _, e} | rest] = tokens, stop) do
    if keyword?(as, "as"), do: {alias, e, rest}, else: {nil, stop, tokens}
  end

  defp read_alias([token], stop) do
    if keyword?(token, "as"), do: syntax!(span(token), "as needs a name after it")
    {nil, stop, [token]}
  end

  defp read_alias(rest, stop), do: {nil, stop, rest}

  defp read_groups([{:word, word, s, e} | rest], acc) do
    {group, rest} =
      case rest do
        [{:lparen, _, _, _}, {:word, grain, _, _}, {:rparen, _, _, stop} | rest] ->
          if String.downcase(word) != "time",
            do: syntax!({s, stop}, "only time takes a grain: time(#{grain})")

          {%{time: grain, span: {s, stop}}, rest}

        rest ->
          if String.downcase(word) == "time",
            do: syntax!({s, e}, "time needs a grain: time(day)")

          {%{field: word, span: {s, e}}, rest}
      end

    case rest do
      [] ->
        Enum.reverse([group | acc])

      [{:comma, _, _, _} = comma | rest] ->
        if rest == [], do: syntax!(span(comma), "a comma needs a group key after it")
        read_groups(rest, [group | acc])

      [token | _] ->
        syntax!(span(token), "group keys are separated by commas")
    end
  end

  defp read_groups([token | _], _acc),
    do: syntax!(span(token), "a group key is a field or time(grain)")

  defp read_sort([{:word, word, s, e} | rest], acc) do
    {name, desc?} =
      case word do
        "-" <> name -> {name, true}
        name -> {name, false}
      end

    if name == "", do: syntax!({s, e}, "sort needs a column name")
    {dir, stop, rest} = read_direction(rest, desc?, {s, e}, name)
    item = %{name: name, dir: dir, span: {s, stop}}

    case rest do
      [] -> Enum.reverse([item | acc])
      [{:comma, _, _, _} | rest] when rest != [] -> read_sort(rest, [item | acc])
      [token | _] -> syntax!(span(token), "sort columns are separated by commas")
    end
  end

  defp read_sort([token | _], _acc), do: syntax!(span(token), "sort takes column names")

  defp read_direction([{:word, word, _, de} | rest] = tokens, desc?, {s, e}, name) do
    case {String.downcase(word), desc?} do
      {dir, false} when dir in ["asc", "desc"] ->
        {dir, de, rest}

      {dir, true} when dir in ["asc", "desc"] ->
        syntax!({s, de}, "-#{name} is already descending; drop the - or the #{word}")

      _other ->
        {direction(desc?), e, tokens}
    end
  end

  defp read_direction(tokens, desc?, {_s, e}, _name), do: {direction(desc?), e, tokens}

  defp direction(true), do: "desc"
  defp direction(false), do: "asc"

  ## Tree shape

  defp branch([node], _kind), do: node
  defp branch([], _kind), do: nil
  defp branch(nodes, kind), do: {kind, nodes, {start(hd(nodes)), stop(List.last(nodes))}}

  defp flatten({kind, children, span}) when kind in [:and, :or] do
    children =
      Enum.flat_map(children, fn child ->
        case flatten(child) do
          {^kind, grand, _span} -> grand
          other -> [other]
        end
      end)

    {kind, children, span}
  end

  defp flatten({:not, child, span}), do: {:not, flatten(child), span}
  defp flatten(node), do: node

  # Every top-level bound has been lifted out by `hoist_ranges/1`, so one
  # still in the tree was written inside parentheses.
  defp refuse_nested_range({kind, children, _span}) when kind in [:and, :or],
    do: Enum.each(children, &refuse_nested_range/1)

  defp refuse_nested_range({:not, child, _span}), do: refuse_nested_range(child)

  defp refuse_nested_range({:leaf, name, _, _, _, span}) when name in ["since", "until"],
    do:
      syntax!(
        span,
        "#{name}: bounds the whole query, so it cannot sit inside parentheses; " <>
          "move it outside the parentheses"
      )

  defp refuse_nested_range(_leaf), do: :ok

  defp read_range_leaves(leaves) do
    Enum.reduce(leaves, %{}, fn {:leaf, name, _, op, value, span}, acc ->
      if op != :eq,
        do:
          syntax!(
            span,
            "#{name}: takes a window such as 7d or today, or an ISO-8601 time"
          )

      key = String.to_existing_atom(name)
      if Map.has_key?(acc, key), do: syntax!(span, "#{name}: is given twice")
      Map.put(acc, key, {value, span})
    end)
  end

  ## Writing a spec out

  @doc """
  The canonical text of a spec — what the explorer's text box shows when the
  builder changes. Every spec has one, and it reads back to the same spec.
  """
  @spec to_text(spec :: Spec.t()) :: String.t()
  def to_text(%Spec{} = spec) do
    range = range_text(spec.filter.time_range)
    where = where_text(spec.filter.where, range != "")
    head = Enum.join(Enum.reject([Atom.to_string(spec.from), where, range], &(&1 == "")), " ")

    stages =
      [
        stats_text(spec),
        sort_text(spec.order_by),
        limit_text(spec),
        shape_text(spec),
        bins_text(spec)
      ]
      |> Enum.reject(&(&1 == ""))

    Enum.join([head | stages], " | ")
  end

  @doc """
  The text of one condition — a filter tree, or any subtree of one — as
  `to_text/1` writes it inside a query: the label a page gives a condition
  its controls cannot draw.
  """
  @spec condition_text(tree :: Filter.tree()) :: String.t()
  def condition_text(tree), do: node_text(tree)

  defp where_text(nil, _range?), do: ""
  defp where_text({:or, _children} = node, true), do: "(" <> node_text(node) <> ")"
  defp where_text(node, _range?), do: node_text(node)

  defp node_text({:and, children}),
    do: Enum.map_join(children, " and ", &child_text(&1, :and))

  defp node_text({:or, children}), do: Enum.map_join(children, " or ", &child_text(&1, :or))

  defp node_text({:not, {kind, _} = node}) when kind in [:and, :or],
    do: "not (#{node_text(node)})"

  defp node_text({:not, node}), do: "not " <> node_text(node)
  defp node_text({field, op, value}), do: leaf_text(Atom.to_string(field), op, value)

  defp child_text({kind, _children} = node, parent) when kind in [:and, :or] and kind != parent,
    do: "(" <> node_text(node) <> ")"

  defp child_text(node, _parent), do: node_text(node)

  defp leaf_text(f, :eq, v), do: "#{f}:#{value_text(v)}"
  defp leaf_text(f, :neq, v), do: "not #{f}:#{value_text(v)}"
  defp leaf_text(f, :in, vs), do: "#{f}:(" <> Enum.map_join(vs, " or ", &value_text/1) <> ")"
  defp leaf_text(f, :nin, vs), do: "not " <> leaf_text(f, :in, vs)
  defp leaf_text(f, :gt, v), do: "#{f} > #{value_text(v)}"
  defp leaf_text(f, :gte, v), do: "#{f} >= #{value_text(v)}"
  defp leaf_text(f, :lt, v), do: "#{f} < #{value_text(v)}"
  defp leaf_text(f, :lte, v), do: "#{f} <= #{value_text(v)}"
  defp leaf_text(f, :between, {low, high}), do: "#{f}:[#{bound_text(low)} TO #{bound_text(high)}]"
  defp leaf_text(f, :contains, v), do: "#{f}:*#{value_text(v)}*"
  defp leaf_text(f, :starts_with, v), do: "#{f}:#{value_text(v)}*"
  defp leaf_text(f, :exists, true), do: "#{f}:*"
  defp leaf_text(f, :exists, false), do: "not #{f}:*"

  defp bound_text(nil), do: "*"
  defp bound_text(value), do: value_text(value)

  @doc """
  A value as the text writes it: bare where it can be read back as the same
  word, double-quoted otherwise.
  """
  @spec value_text(value :: term()) :: String.t()
  def value_text(value) do
    text = scalar_text(value)
    if bare?(text), do: text, else: quote_text(text)
  end

  defp scalar_text(value) when is_binary(value), do: value
  defp scalar_text(value) when is_integer(value), do: Integer.to_string(value)
  defp scalar_text(value) when is_boolean(value), do: Atom.to_string(value)
  # `:scientific` is Decimal's exact form: `:normal` writes 1E+2 as "100",
  # which reads back with a different exponent.
  defp scalar_text(%Decimal{} = value), do: Decimal.to_string(value, :scientific)
  defp scalar_text(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp scalar_text(value) when is_atom(value), do: Atom.to_string(value)

  defp bare?(""), do: false

  defp bare?(text) do
    Regex.match?(~r/\A[^\s()\[\]{}|,"*]+\z/u, text) and
      String.downcase(text) not in @keywords and
      not String.starts_with?(text, ["<", ">", "=", ":"])
  end

  defp quote_text(text),
    do: "\"" <> (text |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")) <> "\""

  defp range_text(nil), do: ""

  defp range_text(%{window: window}) when not is_nil(window),
    do: "since:" <> Map.get(@window_text, window, Atom.to_string(window))

  defp range_text(%{from: from, to: to}) do
    [from && "since:" <> DateTime.to_iso8601(from), to && "until:" <> DateTime.to_iso8601(to)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp stats_text(%Spec{aggregate: [], group_by: []}), do: ""

  defp stats_text(%Spec{aggregate: aggs, group_by: groups}) do
    aggs = Enum.map_join(aggs, ", ", &agg_text/1)
    groups = Enum.map_join(groups, ", ", &group_text/1)

    ["stats", aggs, groups != "" && "by " <> groups]
    |> Enum.reject(&(&1 in ["", false]))
    |> Enum.join(" ")
  end

  defp agg_text(%{agg: agg, measure: measure, as: as}) do
    measure = if measure in [nil, :error_rate], do: nil, else: measure
    call = "#{agg}(#{measure})"
    if as == Spec.default_alias(agg, measure), do: call, else: call <> " as " <> as
  end

  defp group_text({:time, grain}), do: "time(#{grain})"
  defp group_text(field), do: Atom.to_string(field)

  defp sort_text([]), do: ""

  defp sort_text(orders),
    do:
      "sort " <>
        Enum.map_join(orders, ", ", fn
          {name, :asc} -> name
          {name, :desc} -> "-" <> name
        end)

  defp limit_text(%Spec{limit: nil}), do: ""
  defp limit_text(%Spec{limit: n}), do: "limit #{n}"
  defp shape_text(%Spec{shape: :table}), do: ""
  defp shape_text(%Spec{shape: shape}), do: "shape #{shape}"
  defp bins_text(%Spec{bins: nil}), do: ""
  defp bins_text(%Spec{bins: n}), do: "bins #{n}"

  ## Completion

  @doc """
  What may be typed at `cursor`: `%{from, to, items}`, where accepting an
  item replaces the characters `from..to` with its `value`. Pure over the
  model; `opts[:options]` may supply a field's option list (keyed by field
  name, values or `{value, label}` pairs) where only the web layer can
  produce it. Never raises.
  """
  @spec complete(text :: String.t(), cursor :: integer(), opts :: keyword()) :: completion()
  def complete(text, cursor, opts \\ []) do
    codepoints =
      if is_binary(text) and String.valid?(text), do: String.to_charlist(text), else: []

    cursor = cursor |> max(0) |> min(length(codepoints))
    {before, after_cursor} = Enum.split(codepoints, cursor)
    word_start = cursor - (before |> Enum.reverse() |> Enum.take_while(&word_char?/1) |> length())
    word_stop = cursor + (after_cursor |> Enum.take_while(&word_char?/1) |> length())
    {head, partial} = Enum.split(before, word_start)
    partial = List.to_string(partial)

    case tokenize(List.to_string(head)) do
      {:ok, tokens} ->
        {from, items} = suggest(tokens, partial, word_start, opts)
        %{from: from, to: word_stop, items: Enum.take(items, @max_items)}

      {:error, _problems} ->
        %{from: cursor, to: cursor, items: []}
    end
  end

  defp word_char?(c), do: c not in @spaces and c != ?" and not is_map_key(@punct, c)

  defp suggest([], partial, from, _opts), do: {from, entity_items(partial)}

  defp suggest([{:word, entity, _, _} | rest], partial, from, opts) do
    entity = Enum.find(Model.published(), &(Atom.to_string(&1) == entity))

    case split_stage(rest) do
      {:filter, tokens} -> suggest_condition(entity, tokens, partial, from, opts)
      :stage_name -> {from, stage_items(partial)}
      {"where", tokens} -> suggest_condition(entity, tokens, partial, from, opts)
      {"stats", tokens} -> {from, stats_items(entity, tokens, partial)}
      {"sort", tokens} -> suggest_sort(entity, rest, tokens, partial, from)
      {"shape", []} -> {from, shape_items(partial)}
      _other -> {from, []}
    end
  end

  defp suggest(_tokens, _partial, from, _opts), do: {from, []}

  # The stage the cursor is in: the tokens after the last pipe.
  defp split_stage(tokens) do
    case tokens |> Enum.reverse() |> Enum.split_while(&(elem(&1, 0) != :pipe)) do
      {after_pipe, []} -> {:filter, Enum.reverse(after_pipe)}
      {[], _pipe_and_before} -> :stage_name
      {after_pipe, _} -> stage_of(Enum.reverse(after_pipe))
    end
  end

  defp stage_of([{:word, name, _, _} | tokens]), do: {String.downcase(name), tokens}
  defp stage_of(_tokens), do: :unknown

  defp suggest_condition(entity, tokens, partial, from, opts) do
    case {:binary.match(partial, ":"), List.last(tokens)} do
      {{at, 1}, _last} ->
        field = binary_part(partial, 0, at)
        value = binary_part(partial, at + 1, byte_size(partial) - at - 1)
        {from + chars(field) + 1, value_items(entity, field, value, opts)}

      {:nomatch, {:word, word, _, _}} ->
        if String.ends_with?(word, ":"),
          do: {from, value_items(entity, String.trim_trailing(word, ":"), partial, opts)},
          else: {from, condition_items(entity, tokens, partial)}

      {:nomatch, _last} ->
        {from, condition_items(entity, tokens, partial)}
    end
  end

  defp condition_items(entity, tokens, partial) do
    after_condition? = tokens != [] and not keyword_last?(tokens)

    connectives =
      if after_condition?,
        do: [
          item("and", :keyword, "both conditions hold"),
          item("or", :keyword, "either condition holds")
        ],
        else: []

    ranges = [
      item("since:", :time, "the time range: a window such as 7d or today, or an ISO-8601 time"),
      item("until:", :time, "the end of an absolute time range")
    ]

    stage_starts =
      if after_condition? or tokens == [],
        do: Enum.map(~w(stats sort limit), &item("| #{&1} ", :stage, stage_detail(&1))),
        else: []

    (connectives ++
       [item("not ", :keyword, "the condition does not hold")] ++ ranges ++ field_items(entity))
    |> Kernel.++(stage_starts)
    |> matching(partial)
  end

  defp keyword_last?(tokens) do
    case List.last(tokens) do
      {:lparen, _, _, _} -> true
      token -> Enum.any?(~w(and or not), &keyword?(token, &1))
    end
  end

  defp field_items(nil), do: []

  defp field_items(entity) do
    for field <- Model.queryable_fields(entity) do
      name = Atom.to_string(field.name)
      %{value: name <> ":", label: name, kind: :field, detail: field_detail(field)}
    end
  end

  defp field_detail(field), do: "#{field.type} · #{field.description}"

  defp value_items(_entity, "since", partial, _opts) do
    Spec.last_presets()
    |> Enum.map(&item(&1, :time, window_detail(&1)))
    |> matching(partial)
  end

  defp value_items(nil, _field, _partial, _opts), do: []

  defp value_items(entity, name, partial, opts) do
    case Model.resolve_field(entity, name) do
      nil ->
        []

      field ->
        field
        |> option_values(opts)
        |> Enum.map(fn {value, label} -> item(value_text(value), label, :value, name) end)
        |> Kernel.++([item("*", :value, "#{name} has any value")])
        |> matching(partial)
    end
  end

  defp option_values(%Model.Field{type: :boolean}, _opts), do: [{true, "true"}, {false, "false"}]

  defp option_values(field, opts) do
    listed = opts |> Keyword.get(:options, %{}) |> Map.get(field.name)

    (listed || Model.options(field) || [])
    |> Enum.map(fn
      {value, label} -> {to_string(value), to_string(label)}
      value -> {to_string(value), to_string(value)}
    end)
  end

  defp stats_items(entity, tokens, partial) do
    case Enum.reverse(tokens) do
      [{:lparen, _, _, _}, {:word, call, _, _} | _] ->
        call_items(entity, String.downcase(call), partial)

      reversed ->
        if Enum.any?(reversed, &keyword?(&1, "by")),
          do: group_items(entity, partial),
          else: agg_items(entity, tokens, partial)
    end
  end

  defp call_items(_entity, "time", partial),
    do:
      Surface.grains()
      |> Enum.map(&item("#{&1})", Atom.to_string(&1), :grain, "time bucket"))
      |> matching(partial)

  defp call_items(nil, _agg, _partial), do: []

  defp call_items(entity, agg, partial) do
    for m <- Model.measures(entity),
        Atom.to_string(m.name) != "error_rate",
        agg in Enum.map(m.aggs, &Atom.to_string/1) do
      item("#{m.name})", Atom.to_string(m.name), :measure, "#{m.unit} · #{m.description}")
    end
    |> matching(partial)
  end

  defp group_items(nil, _partial), do: []

  defp group_items(entity, partial) do
    fields =
      for field <- Model.queryable_fields(entity), Model.groupable?(field) do
        name = Atom.to_string(field.name)
        item(name, :field, field_detail(field))
      end

    matching(
      [item("time(", :grain, "bucket rows by time: time(hour), time(day)…") | fields],
      partial
    )
  end

  defp agg_items(entity, tokens, partial) do
    rowwise =
      [item("count()", :aggregation, "how many rows match")] ++
        if entity && Model.measure(entity, :error_rate),
          do: [item("error_rate()", :aggregation, "the share of requests that did not succeed")],
          else: []

    calls =
      for agg <- Surface.aggregations(),
          agg not in [:count, :error_rate],
          do: item("#{agg}(", :aggregation, agg_detail(agg))

    by =
      if match?([_ | _], tokens) and elem(List.last(tokens), 0) in [:rparen, :word],
        do: [item("by ", :keyword, "split the aggregates by fields or time")],
        else: []

    matching(by ++ rowwise ++ calls, partial)
  end

  defp suggest_sort(entity, stage_tokens_before, _tokens, partial, from) do
    {prefix, from} =
      case partial do
        "-" <> rest -> {rest, from + 1}
        partial -> {partial, from}
      end

    columns =
      stage_tokens_before
      |> stats_columns()
      |> case do
        [] -> ungrouped_columns(entity)
        columns -> columns
      end

    {from,
     columns
     |> Enum.map(&item(&1, :column, "sort by #{&1}; -#{&1} for descending"))
     |> matching(prefix)}
  end

  # The result columns an earlier `| stats` names, read as the parser reads
  # it; a stage that does not parse yet offers nothing.
  defp stats_columns(tokens) do
    case after_stats(tokens) do
      nil ->
        []

      body ->
        %{aggs: aggs, groups: groups} =
          body |> Enum.take_while(&(elem(&1, 0) != :pipe)) |> read_stats()

        Enum.map(groups, &group_column/1) ++ Enum.map(aggs, &agg_column/1)
    end
  catch
    {:syntax, _problem} -> []
  end

  defp after_stats([{:pipe, _, _, _}, stage | rest]) do
    if keyword?(stage, "stats"), do: rest, else: after_stats([stage | rest])
  end

  defp after_stats([_token | rest]), do: after_stats(rest)
  defp after_stats([]), do: nil

  defp group_column(%{time: _grain}), do: "time"
  defp group_column(%{field: field}), do: field

  defp agg_column(%{as: as}) when is_binary(as), do: as
  defp agg_column(%{name: name, measure: m}) when m in [nil, "*"], do: name
  defp agg_column(%{name: name, measure: measure}), do: "#{name}_#{measure}"

  defp ungrouped_columns(nil), do: []

  defp ungrouped_columns(entity) do
    view = Model.view(entity)

    for field <- Model.fields(entity),
        Map.has_key?(view.columns, field.name),
        do: Atom.to_string(field.name)
  end

  defp entity_items(partial) do
    Model.published()
    |> Enum.map(
      &item(Atom.to_string(&1) <> " ", Atom.to_string(&1), :entity, Model.view(&1).description)
    )
    |> matching(partial)
  end

  defp stage_items(partial),
    do: @stages |> Enum.map(&item(&1 <> " ", &1, :stage, stage_detail(&1))) |> matching(partial)

  defp shape_items(partial),
    do:
      Spec.shapes()
      |> Enum.map(&item(Atom.to_string(&1), :shape, "draw the answer as #{&1}"))
      |> matching(partial)

  defp stage_detail("where"), do: "another condition, and-ed with the first"
  defp stage_detail("stats"), do: "aggregate: count(), sum(measure) … by fields or time(grain)"
  defp stage_detail("sort"), do: "order the result: sort -column for descending"
  defp stage_detail("limit"), do: "keep the first n rows"
  defp stage_detail("shape"), do: "table, stat, timeseries, bar, pie or histogram"
  defp stage_detail("bins"), do: "how many buckets a histogram cuts"

  defp window_detail(name) do
    if name in Enum.map(Filter.calendar_windows(), &Atom.to_string/1),
      do: "calendar window, UTC: " <> String.replace(name, "_", " "),
      else: "the last " <> name
  end

  defp agg_detail(:sum), do: "the total"
  defp agg_detail(:avg), do: "the mean"
  defp agg_detail(:min), do: "the smallest value"
  defp agg_detail(:max), do: "the largest value"
  defp agg_detail(:p50), do: "the median"
  defp agg_detail(:p95), do: "the 95th percentile"
  defp agg_detail(:p99), do: "the 99th percentile"
  defp agg_detail(agg), do: Atom.to_string(agg)

  defp item(value, kind, detail),
    do: %{value: value, label: String.trim(value), kind: kind, detail: detail}

  defp item(value, label, kind, detail),
    do: %{value: value, label: label, kind: kind, detail: detail}

  # A prefix of the value, or of any dotted segment of it (`user` finds
  # `session.user`), case-insensitively.
  defp matching(items, ""), do: items

  defp matching(items, partial) do
    partial = String.downcase(partial)

    Enum.filter(items, fn %{label: label, value: value} ->
      Enum.any?([label, value], fn text ->
        text = String.downcase(text)
        String.starts_with?(text, partial) or String.contains?(text, "." <> partial)
      end)
    end)
  end

  ## Helpers

  defp keyword?({:word, word, _, _}, keyword), do: String.downcase(word) == keyword
  defp keyword?(_token, _keyword), do: false

  defp span({_type, _text, s, e}), do: {s, e}
  defp text({:string, value, _, _}), do: ~s("#{value}")
  defp text({_type, value, _, _}), do: value

  defp start({_type, _text, s, _e}), do: s
  defp start({_kind, _children, {s, _e}}), do: s
  defp start({:leaf, _, _, _, _, {s, _e}}), do: s

  defp stop({_kind, _children, {_s, e}}), do: e
  defp stop({:leaf, _, _, _, _, {_s, e}}), do: e

  # Offsets are codepoints throughout — the lexer's unit, and what the
  # browser recovers with `Array.from` — never graphemes: a combining mark
  # is one grapheme with its base and two positions here.
  defp chars(text), do: text |> String.to_charlist() |> length()

  defp entity_names, do: Enum.map_join(Model.published(), ", ", &Atom.to_string/1)
end
