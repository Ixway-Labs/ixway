defmodule Ixway.Dialect.Json do
  @moduledoc """
  Surgical JSON edits for the request path.

  When an alias resolves to a different backend model, only the top-level
  `"model"` value may change — everything else must relay byte-identical
  (positional system blocks, cache prefixes, and float
  formatting inside content are all load-bearing). This module performs that
  one splice with a depth-aware scanner instead of a decode→re-encode round
  trip.

  The scanner consumes the document with `<<c, rest::binary>>` heads so the
  compiler keeps one match context across the whole walk — no per-byte
  `binary_part/3` sub-binary, and skipped members are never materialized
  (an earlier scanner allocated a one-byte sub-binary
  per byte and copied every skipped string's content). Key comparison walks
  the wire bytes against the target key in place. Absolute byte offsets ride
  alongside the match context because the splice needs positions into the
  original binary.
  """

  @doc """
  Replaces the top-level string value of `key`, leaving every other byte of
  the document untouched. Returns `:error` when the key is absent, not a
  string, or the document is not a JSON object.
  """
  @spec replace_top_level_string(json :: binary(), key :: binary(), new_value :: binary()) ::
          {:ok, binary()} | :error
  def replace_top_level_string(json, key, new_value)
      when is_binary(json) and is_binary(key) and is_binary(new_value) do
    with {:ok, iodata} <- splice_top_level_string(json, key, new_value) do
      {:ok, IO.iodata_to_binary(iodata)}
    end
  end

  @doc """
  `replace_top_level_string/3` without the copy: iodata whose two large parts
  are sub-binaries of `json`, so the document is shared rather than
  duplicated. The request path sends this as the upstream body — a stream
  holds its body for its whole life, and copying a multi-megabyte request to
  change one short string doubled what each rerouted stream kept resident.
  """
  @spec splice_top_level_string(json :: binary(), key :: binary(), new_value :: binary()) ::
          {:ok, iodata()} | :error
  def splice_top_level_string(json, key, new_value)
      when is_binary(json) and is_binary(key) and is_binary(new_value) do
    with {:ok, {start, len}} <- find_value_span(json, key) do
      {:ok,
       [
         binary_part(json, 0, start),
         Jason.encode!(new_value),
         binary_part(json, start + len, byte_size(json) - start - len)
       ]}
    end
  rescue
    # Malformed JSON: the caller falls back to a decode→encode rewrite and
    # records the fidelity loss.
    _ -> :error
  end

  @doc """
  Inserts `members` as the first members of a top-level object, leaving every
  byte the client sent in place after them. `body` is a binary or the iodata
  `splice_top_level_string/3` returns, whose first part holds the opening
  brace. The caller must know none of the keys is already present: a JSON
  object with a key twice is read differently by different parsers.

  Returns `:error` for anything but a non-empty object.
  """
  @spec prepend_top_level_members(body :: iodata(), members :: [{String.t(), term()}]) ::
          {:ok, iodata()} | :error
  def prepend_top_level_members(body, []), do: {:ok, body}

  def prepend_top_level_members(body, members) when is_binary(body) do
    encoded =
      Enum.map(members, fn {key, value} -> [Jason.encode!(key), ?:, Jason.encode!(value), ?,] end)

    with {:ok, brace} <- open_brace(body) do
      {:ok,
       [
         binary_part(body, 0, brace + 1),
         encoded,
         binary_part(body, brace + 1, byte_size(body) - brace - 1)
       ]}
    end
  end

  def prepend_top_level_members([head | tail], members) when is_binary(head) do
    case prepend_top_level_members(head, members) do
      {:ok, head} -> {:ok, [head | tail]}
      # The brace and the first member may sit in different parts.
      :error -> prepend_top_level_members(IO.iodata_to_binary([head | tail]), members)
    end
  end

  def prepend_top_level_members(body, members),
    do: prepend_top_level_members(IO.iodata_to_binary(body), members)

  # The opening brace's offset, provided a member follows it.
  defp open_brace(json) do
    case skip_ws(json, 0) do
      {<<?{, rest::binary>>, pos} ->
        case skip_ws(rest, pos + 1) do
          {<<?", _::binary>>, _} -> {:ok, pos}
          _empty_or_invalid -> :error
        end

      _not_an_object ->
        :error
    end
  end

  defp find_value_span(json, key) do
    {rest, pos} = skip_ws(json, 0)

    case rest do
      <<?{, rest::binary>> ->
        {rest, pos} = skip_ws(rest, pos + 1)
        member(rest, pos, key)

      _other ->
        :error
    end
  end

  # Positioned at a member key. Anything that is not an opening quote —
  # including "}" for an empty object — means the key was never found.
  defp member(<<?", rest::binary>>, pos, key) do
    {matched, rest, pos} = match_key(rest, pos + 1, key)
    {rest, pos} = skip_ws(rest, pos)
    <<?:, rest::binary>> = rest
    {rest, value_start} = skip_ws(rest, pos + 1)

    case {matched, rest} do
      {:match, <<?", value_rest::binary>>} ->
        {_rest, after_value} = skip_string(value_rest, value_start + 1)
        {:ok, {value_start, after_value - value_start}}

      # Key mismatch, or a matching key whose value is not a string: keep
      # scanning — a later duplicate member may still satisfy the caller.
      _no_string_value ->
        {rest, pos} = skip_value(rest, value_start)
        next_member(rest, pos, key)
    end
  end

  defp member(_rest, _pos, _key), do: :error

  defp next_member(rest, pos, key) do
    case skip_ws(rest, pos) do
      {<<?,, rest::binary>>, pos} ->
        {rest, pos} = skip_ws(rest, pos + 1)
        member(rest, pos, key)

      _other ->
        :error
    end
  end

  # Compares a member key against `key` while scanning to its closing quote —
  # raw, still-escaped wire bytes on both sides, so no content is ever built.
  # On first divergence the remainder degrades to a plain skip. Entered just
  # past the opening quote; returns `{verdict, rest, pos}` just past the
  # closing one.
  defp match_key(<<?", rest::binary>>, pos, <<>>), do: {:match, rest, pos + 1}
  defp match_key(<<?", rest::binary>>, pos, _key), do: {:nomatch, rest, pos + 1}

  defp match_key(<<?\\, c, rest::binary>>, pos, <<?\\, c, key::binary>>),
    do: match_key(rest, pos + 2, key)

  defp match_key(<<?\\, _c, rest::binary>>, pos, _key), do: nomatch_string(rest, pos + 2)
  defp match_key(<<c, rest::binary>>, pos, <<c, key::binary>>), do: match_key(rest, pos + 1, key)
  defp match_key(<<_c, rest::binary>>, pos, _key), do: nomatch_string(rest, pos + 1)
  defp match_key(<<>>, _pos, _key), do: raise(ArgumentError, "unterminated string")

  defp nomatch_string(rest, pos) do
    {rest, pos} = skip_string(rest, pos)
    {:nomatch, rest, pos}
  end

  # Entered just past the opening quote; returns {rest, pos} just past the
  # closing one.
  defp skip_string(<<?", rest::binary>>, pos), do: {rest, pos + 1}
  defp skip_string(<<?\\, _c, rest::binary>>, pos), do: skip_string(rest, pos + 2)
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
