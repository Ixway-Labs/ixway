defmodule Ixway.Shape.Splicer do
  @moduledoc """
  The raw-byte scanner and splicer under request shaping.

  Shaping rewrites the `content` of `tool_result` blocks inside `messages`
  and nothing else, and every byte outside a rewritten range must reach
  upstream exactly as the client sent it. Elixir maps do not preserve key
  order, so `Jason.decode |> Jason.encode!` rewrites every byte of the body
  — a prompt-cache bust on its own — and `Jason.decode` is precisely the
  step that discards positions: nothing in the observation plane knows where
  a block's bytes sit (`Ixway.Observe.Blocks.walk/1` works over the parsed
  map, and its `byte_len` is the re-encoded canonical form). So this module
  walks the wire bytes structurally, never decodes, and reports **spans**:
  the byte range of each `tool_result` block's `content` value, addressed by
  the `(message_index, block_index)` the observation plane would give the
  same block.

  ## What a span is

  The value bytes only — the JSON string literal including its quotes, or
  the array including its brackets — never the key, never the block's other
  members (`tool_use_id`, `is_error`, `cache_control` are untouched). A
  `content` that is neither a string nor an array (`null`, absent, an
  object) yields no span: there is nothing shaping could replace with a
  value of the same kind.

  ## Addressing agrees with the observation plane by construction

  `message_index` is the element's index in `messages`; `block_index` is the
  block's index in that message's `content` array. A message whose `content`
  is a bare string is a single text block and can carry no `tool_result`,
  so it yields no span, which is what `Blocks.walk/1` sees too after lifting
  it. Duplicate keys follow the decoder: Jason on this runtime (1.4.5 over
  OTP's `:json`) keeps the **first** occurrence of a repeated key, so the
  first `messages`, `content`, or `type` wins here too and a body the
  decoder reads one way is never spliced another — the corpus test pins the
  agreement rather than the rule, so a decoder that changes its mind fails
  the suite instead of silently diverging. `role: "system"` inside
  `messages` and unknown block types are walked like anything else — the
  open-list rule. Keys are compared on their wire bytes, so an escaped
  spelling of `type` or `content` is treated as a different key: the
  fail-safe direction, since an unmatched key yields no span.

  ## Cost

  Structural bytes use one match context; strings advance eight ordinary
  bytes at a time, falling back to single bytes at quotes, escapes and the
  tail. Spans are prepended and reversed once. Linear in body size; the
  scanner never materializes a skipped value.
  """

  @typedoc """
  One `tool_result` content range. `start` and `len` are byte offsets into
  the scanned body; `kind` is the JSON type of the value the span covers.
  """
  @type span :: %{
          message_index: non_neg_integer(),
          block_index: non_neg_integer(),
          kind: :string | :array,
          start: non_neg_integer(),
          len: non_neg_integer()
        }

  @doc """
  Finds every `tool_result` content span in a raw request body, in body
  order.

  `:error` for anything that is not a JSON object the scanner can walk to
  its end — the caller forwards the body untouched; a body the scanner cannot
  read is a body shaping must not touch.
  """
  @spec scan(body :: binary()) :: {:ok, [span()]} | :error
  def scan(body) when is_binary(body) do
    {rest, pos} = skip_ws(body, 0)

    case rest do
      <<?{, rest::binary>> ->
        {rest, pos} = skip_ws(rest, pos + 1)
        {spans, rest, pos} = top_members(rest, pos, nil)
        {rest, _pos} = skip_ws(rest, pos)
        if rest == <<>>, do: {:ok, Enum.reverse(spans)}, else: :error

      _not_an_object ->
        :error
    end
  rescue
    # Malformed JSON (an unterminated string or container, a stray byte
    # where a separator belongs). The scanner raises where `Ixway.Dialect.Json`
    # does, and the answer to a body it cannot walk is "do not touch it".
    e in [ArgumentError, MatchError, FunctionClauseError, CaseClauseError] ->
      _ = e
      :error
  end

  @doc """
  The bytes a span covers.
  """
  @spec slice(body :: binary(), span()) :: binary()
  def slice(body, %{start: start, len: len}), do: binary_part(body, start, len)

  @doc """
  Replaces each span's bytes with the given replacement — already-encoded
  JSON value bytes — and nothing else: `bytes[0..start] ++ replacement ++
  bytes[end..]`, applied to every span in ascending order.

  Spans must not overlap; overlapping spans are a programming error and
  raise. An empty replacement list returns the body unchanged.
  """
  @spec splice(body :: binary(), replacements :: [{span(), iodata()}]) :: binary()
  def splice(body, []) when is_binary(body), do: body

  def splice(body, replacements) when is_binary(body) and is_list(replacements) do
    {pieces, cursor} =
      replacements
      |> Enum.sort_by(fn {%{start: start}, _replacement} -> start end)
      |> Enum.reduce({[], 0}, fn {%{start: start, len: len}, replacement}, {acc, cursor} ->
        if start < cursor do
          raise ArgumentError, "overlapping spans at byte #{start} (cursor #{cursor})"
        end

        {[replacement, binary_part(body, cursor, start - cursor) | acc], start + len}
      end)

    IO.iodata_to_binary(
      Enum.reverse([binary_part(body, cursor, byte_size(body) - cursor) | pieces])
    )
  end

  ## Top level: find `messages`

  # Positioned at a member key or at the closing brace. `spans` is `nil`
  # until a `messages` array has been walked, so a repeated key is skipped
  # (first wins). Returns {spans, rest, pos} just past the closing brace.
  defp top_members(<<?}, rest::binary>>, pos, spans), do: {spans || [], rest, pos + 1}

  defp top_members(<<?", rest::binary>>, pos, spans) do
    {matched, rest, pos} = match_key(rest, pos + 1, "messages")
    {rest, pos} = expect_colon(rest, pos)

    {spans, rest, pos} =
      case {matched, spans, rest} do
        {:match, nil, <<?[, rest::binary>>} ->
          messages(rest, pos + 1, 0, [])

        {:match, nil, _not_an_array} ->
          {rest, pos} = skip_value(rest, pos)
          {[], rest, pos}

        _seen_or_other_key ->
          {rest, pos} = skip_value(rest, pos)
          {spans, rest, pos}
      end

    {rest, pos} = skip_ws(rest, pos)
    top_members_next(rest, pos, spans)
  end

  defp top_members(_rest, _pos, _spans), do: raise(ArgumentError, "expected a member or }")

  defp top_members_next(<<?,, rest::binary>>, pos, spans) do
    {rest, pos} = after_comma(rest, pos + 1)
    top_members(rest, pos, spans)
  end

  defp top_members_next(<<?}, _rest::binary>> = rest, pos, spans),
    do: top_members(rest, pos, spans)

  defp top_members_next(_rest, _pos, _spans), do: raise(ArgumentError, "expected , or }")

  ## messages: an array of messages

  # Entered just past `[`; returns {spans, rest, pos} just past `]`.
  defp messages(rest, pos, index, spans) do
    {rest, pos} = skip_ws(rest, pos)

    case rest do
      <<?], rest::binary>> ->
        {spans, rest, pos + 1}

      <<?{, rest::binary>> ->
        {rest, pos} = skip_ws(rest, pos + 1)
        {spans, rest, pos} = message_members(rest, pos, index, spans, false)
        messages_next(rest, pos, index, spans)

      _not_an_object ->
        # Open list: a non-object message is carried, never rejected, and
        # holds no block the shaper addresses.
        {rest, pos} = skip_value(rest, pos)
        messages_next(rest, pos, index, spans)
    end
  end

  defp messages_next(rest, pos, index, spans) do
    case skip_ws(rest, pos) do
      {<<?,, rest::binary>>, pos} ->
        {rest, pos} = after_comma(rest, pos + 1)
        messages(rest, pos, index + 1, spans)

      {<<?], rest::binary>>, pos} ->
        {spans, rest, pos + 1}

      _other ->
        raise ArgumentError, "expected , or ] in messages"
    end
  end

  # One message object. Blocks are prepended straight onto the shared
  # accumulator; `seen?` records that a `content` key has already been
  # walked, so a repeated one is skipped (first wins).
  defp message_members(<<?}, rest::binary>>, pos, _index, spans, _seen?),
    do: {spans, rest, pos + 1}

  defp message_members(<<?", rest::binary>>, pos, index, spans, seen?) do
    {matched, rest, pos} = match_key(rest, pos + 1, "content")
    {rest, pos} = expect_colon(rest, pos)

    {spans, rest, pos, seen?} =
      case {matched, seen?, rest} do
        {:match, false, <<?[, rest::binary>>} ->
          {spans, rest, pos} = blocks(rest, pos + 1, index, 0, spans)
          {spans, rest, pos, true}

        {:match, false, _not_an_array} ->
          # A bare string, null, or anything else: one text block at most,
          # never a tool_result.
          {rest, pos} = skip_value(rest, pos)
          {spans, rest, pos, true}

        _seen_or_other_key ->
          {rest, pos} = skip_value(rest, pos)
          {spans, rest, pos, seen?}
      end

    {rest, pos} = skip_ws(rest, pos)
    message_members_next(rest, pos, index, spans, seen?)
  end

  defp message_members(_rest, _pos, _index, _spans, _seen?),
    do: raise(ArgumentError, "expected a member or } in message")

  defp message_members_next(<<?,, rest::binary>>, pos, index, spans, seen?) do
    {rest, pos} = after_comma(rest, pos + 1)
    message_members(rest, pos, index, spans, seen?)
  end

  defp message_members_next(<<?}, _rest::binary>> = rest, pos, index, spans, seen?),
    do: message_members(rest, pos, index, spans, seen?)

  defp message_members_next(_rest, _pos, _index, _spans, _seen?),
    do: raise(ArgumentError, "expected , or } in message")

  ## content: an array of blocks

  # Entered just past `[`; returns {spans_rev, rest, pos} just past `]`.
  # `spans_rev` is newest-first, matching the outer accumulator's order.
  defp blocks(rest, pos, message_index, block_index, spans) do
    {rest, pos} = skip_ws(rest, pos)

    case rest do
      <<?], rest::binary>> ->
        {spans, rest, pos + 1}

      <<?{, rest::binary>> ->
        {rest, pos} = skip_ws(rest, pos + 1)
        {span, rest, pos} = block_members(rest, pos, message_index, block_index, nil, nil)
        spans = if span, do: [span | spans], else: spans
        blocks_next(rest, pos, message_index, block_index, spans)

      _not_an_object ->
        {rest, pos} = skip_value(rest, pos)
        blocks_next(rest, pos, message_index, block_index, spans)
    end
  end

  defp blocks_next(rest, pos, message_index, block_index, spans) do
    case skip_ws(rest, pos) do
      {<<?,, rest::binary>>, pos} ->
        {rest, pos} = after_comma(rest, pos + 1)
        blocks(rest, pos, message_index, block_index + 1, spans)

      {<<?], rest::binary>>, pos} ->
        {spans, rest, pos + 1}

      _other ->
        raise ArgumentError, "expected , or ] in content"
    end
  end

  # One block object. Keys arrive in any order, so the verdict — is this a
  # tool_result, and where is its content — is settled when the object
  # closes. `type` and `content` are each `nil` until first seen and then
  # fixed (first wins); `content` becomes a span, or `:none` for a value of
  # a kind shaping cannot replace.
  defp block_members(<<?}, rest::binary>>, pos, _mi, _bi, type, content) do
    span = if type == :tool_result and is_map(content), do: content, else: nil
    {span, rest, pos + 1}
  end

  defp block_members(<<?", rest::binary>>, pos, mi, bi, type, content) do
    {key, rest, pos} = match_key2(rest, pos + 1, "type", "content")
    {rest, value_start} = expect_colon(rest, pos)
    {type, content, rest, pos} = block_member(key, rest, value_start, {mi, bi}, type, content)
    {rest, pos} = skip_ws(rest, pos)
    block_members_next(rest, pos, mi, bi, type, content)
  end

  defp block_members(_rest, _pos, _mi, _bi, _type, _content),
    do: raise(ArgumentError, "expected a member or } in block")

  # One member of a block, positioned at its value. Returns the updated
  # `{type, content, rest, pos}`. The first `type` that is a string settles
  # the verdict; the first `content` that is a string or an array becomes
  # the span. A first `type` that is not a string, or a first `content` of
  # another kind, still claims its slot (`:other` / `:none`) so a later
  # duplicate cannot — first wins either way.
  defp block_member(:first, <<?", rest::binary>>, value_start, _address, nil, content) do
    {verdict, rest, pos} = match_key(rest, value_start + 1, "tool_result")
    {if(verdict == :match, do: :tool_result, else: :other), content, rest, pos}
  end

  defp block_member(:second, <<?", rest::binary>>, value_start, {mi, bi}, type, nil) do
    {rest, pos} = skip_string(rest, value_start + 1)
    {type, span(mi, bi, :string, value_start, pos), rest, pos}
  end

  defp block_member(:second, <<?[, rest::binary>>, value_start, {mi, bi}, type, nil) do
    {rest, pos} = skip_container(rest, value_start + 1, 1)
    {type, span(mi, bi, :array, value_start, pos), rest, pos}
  end

  defp block_member(key, rest, value_start, _address, type, content) do
    {rest, pos} = skip_value(rest, value_start)
    {type || claim(key, :first, :other), content || claim(key, :second, :none), rest, pos}
  end

  defp claim(key, key, marker), do: marker
  defp claim(_key, _slot, _marker), do: nil

  defp block_members_next(<<?,, rest::binary>>, pos, mi, bi, type, content) do
    {rest, pos} = after_comma(rest, pos + 1)
    block_members(rest, pos, mi, bi, type, content)
  end

  defp block_members_next(<<?}, _rest::binary>> = rest, pos, mi, bi, type, content),
    do: block_members(rest, pos, mi, bi, type, content)

  defp block_members_next(_rest, _pos, _mi, _bi, _type, _content),
    do: raise(ArgumentError, "expected , or } in block")

  defp span(message_index, block_index, kind, start, stop) do
    %{
      message_index: message_index,
      block_index: block_index,
      kind: kind,
      start: start,
      len: stop - start
    }
  end

  ## Key matching — raw wire bytes against the target, no content built

  # Entered just past the opening quote of a key; returns {verdict, rest,
  # pos} just past the closing quote. On first divergence the remainder
  # degrades to a plain skip.
  defp match_key(<<?", rest::binary>>, pos, <<>>), do: {:match, rest, pos + 1}
  defp match_key(<<?", rest::binary>>, pos, _key), do: {:nomatch, rest, pos + 1}

  defp match_key(<<?\\, c, rest::binary>>, pos, <<?\\, c, key::binary>>),
    do: match_key(rest, pos + 2, key)

  defp match_key(<<?\\, _c, rest::binary>>, pos, _key), do: nomatch_string(rest, pos + 2)
  defp match_key(<<c, rest::binary>>, pos, <<c, key::binary>>), do: match_key(rest, pos + 1, key)
  defp match_key(<<_c, rest::binary>>, pos, _key), do: nomatch_string(rest, pos + 1)
  defp match_key(<<>>, _pos, _key), do: raise(ArgumentError, "unterminated string")

  # Two candidates at once, for a block's members: `:first`, `:second`, or
  # `:neither`.
  defp match_key2(<<?", rest::binary>>, pos, <<>>, _second), do: {:first, rest, pos + 1}
  defp match_key2(<<?", rest::binary>>, pos, _first, <<>>), do: {:second, rest, pos + 1}
  defp match_key2(<<?", rest::binary>>, pos, _first, _second), do: {:neither, rest, pos + 1}

  defp match_key2(<<c, rest::binary>>, pos, <<c, first::binary>>, <<c, second::binary>>)
       when c != ?\\,
       do: match_key2(rest, pos + 1, first, second)

  defp match_key2(<<c, rest::binary>>, pos, <<c, first::binary>>, _second) when c != ?\\,
    do: match_key1(rest, pos + 1, first, :first)

  defp match_key2(<<c, rest::binary>>, pos, _first, <<c, second::binary>>) when c != ?\\,
    do: match_key1(rest, pos + 1, second, :second)

  defp match_key2(<<?\\, _c, rest::binary>>, pos, _first, _second),
    do: neither_string(rest, pos + 2)

  defp match_key2(<<_c, rest::binary>>, pos, _first, _second), do: neither_string(rest, pos + 1)
  defp match_key2(<<>>, _pos, _first, _second), do: raise(ArgumentError, "unterminated string")

  defp match_key1(rest, pos, key, which) do
    case match_key(rest, pos, key) do
      {:match, rest, pos} -> {which, rest, pos}
      {:nomatch, rest, pos} -> {:neither, rest, pos}
    end
  end

  defp neither_string(rest, pos) do
    {rest, pos} = skip_string(rest, pos)
    {:neither, rest, pos}
  end

  defp nomatch_string(rest, pos) do
    {rest, pos} = skip_string(rest, pos)
    {:nomatch, rest, pos}
  end

  # A comma must be followed by another member or element: `[1,]` and
  # `{"a":1,}` are not JSON, and the decoder that ran before this scanner
  # would not have accepted them.
  defp after_comma(rest, pos) do
    case skip_ws(rest, pos) do
      {<<c, _::binary>>, _pos} when c in ~c(]}) -> raise ArgumentError, "trailing comma"
      {rest, pos} -> {rest, pos}
    end
  end

  defp expect_colon(rest, pos) do
    {rest, pos} = skip_ws(rest, pos)
    <<?:, rest::binary>> = rest
    skip_ws(rest, pos + 1)
  end

  ## Skipping

  # Entered just past the opening quote; returns {rest, pos} just past the
  # closing one.
  defp skip_string(<<?", rest::binary>>, pos), do: {rest, pos + 1}
  defp skip_string(<<?\\, _escaped, rest::binary>>, pos), do: skip_string(rest, pos + 2)

  # An escape consumes exactly its following byte; neither byte can be
  # skipped by the ordinary run, even across a chunk boundary.
  defp skip_string(<<a, b, c, d, e, f, g, h, rest::binary>>, pos)
       when a not in [34, 92] and b not in [34, 92] and c not in [34, 92] and
              d not in [34, 92] and e not in [34, 92] and f not in [34, 92] and
              g not in [34, 92] and h not in [34, 92],
       do: skip_string(rest, pos + 8)

  defp skip_string(<<_c, rest::binary>>, pos), do: skip_string(rest, pos + 1)
  defp skip_string(<<>>, _pos), do: raise(ArgumentError, "unterminated string")

  defp skip_value(<<?", rest::binary>>, pos), do: skip_string(rest, pos + 1)

  defp skip_value(<<c, rest::binary>>, pos) when c in ~c({[),
    do: skip_container(rest, pos + 1, 1)

  defp skip_value(<<>>, _pos), do: raise(ArgumentError, "unexpected end of document")
  defp skip_value(rest, pos), do: skip_scalar(rest, pos)

  # Entered at depth >= 1 only: the close clause returns directly at depth 1
  # rather than recursing to zero.
  defp skip_container(<<?", rest::binary>>, pos, depth) do
    {rest, pos} = skip_string(rest, pos + 1)
    skip_container(rest, pos, depth)
  end

  defp skip_container(<<c, rest::binary>>, pos, depth) when c in ~c({[),
    do: skip_container(rest, pos + 1, depth + 1)

  defp skip_container(<<c, rest::binary>>, pos, 1) when c in ~c(}]), do: {rest, pos + 1}

  defp skip_container(<<c, rest::binary>>, pos, depth) when c in ~c(}]),
    do: skip_container(rest, pos + 1, depth - 1)

  defp skip_container(<<_c, rest::binary>>, pos, depth), do: skip_container(rest, pos + 1, depth)
  defp skip_container(<<>>, _pos, _depth), do: raise(ArgumentError, "unterminated container")

  defp skip_scalar(<<c, _::binary>> = rest, pos) when c in ~c(,}] \t\n\r), do: {rest, pos}
  defp skip_scalar(<<_c, rest::binary>>, pos), do: skip_scalar(rest, pos + 1)
  defp skip_scalar(<<>>, pos), do: {<<>>, pos}

  defp skip_ws(<<c, rest::binary>>, pos) when c in ~c( \t\n\r), do: skip_ws(rest, pos + 1)
  defp skip_ws(rest, pos), do: {rest, pos}
end
