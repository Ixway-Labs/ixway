defmodule Ixway.Shape.Wrapper do
  @moduledoc """
  The harness wrapper around a tool result's real content, and the split
  that lets a family shape the content and keep the wrapper verbatim.

  Claude Code appends `<system-reminder>…</system-reminder>` segments to
  tool-result content before the request goes upstream — a token budget, a
  todo nudge, the agent roster — trailing after a blank line most of the
  time, leading sometimes, several at once occasionally. A family that
  requires the whole content to be its grammar never sees Claude Code
  traffic at all, which is why the lossless `json_array` family folded
  nothing on the benchmark harness corpus.

  `split/1` returns `{leading, target, trailing}`: the leading run of
  reminder segments (with the whitespace around them), the content between,
  and the trailing run. The one property every caller relies on is byte
  identity — `leading <> target <> trailing` is the input — so a family that
  shapes the target and re-emits the ends changes nothing it did not mean
  to, and the original a marker redeems to is exactly the target.

  A segment has to be complete (`<system-reminder>` … `</system-reminder>`)
  and at an end of the content; anything else — a reminder mid-text, an
  unterminated one, one quoted inside JSON — is content.
  """

  @open "<system-reminder>"
  @close "</system-reminder>"

  @doc "Splits content into its leading wrapper, the target, and its trailing wrapper."
  @spec split(content :: binary()) :: {binary(), binary(), binary()}
  def split(content) when is_binary(content) do
    lead = leading_length(content)
    rest = binary_part(content, lead, byte_size(content) - lead)
    trail = trailing_length(rest)
    target = binary_part(rest, 0, byte_size(rest) - trail)
    {binary_part(content, 0, lead), target, binary_part(rest, byte_size(target), trail)}
  end

  # How many leading bytes are wrapper: whitespace, then one or more complete
  # segments each followed by whitespace. Zero segments means zero bytes —
  # leading whitespace on plain content is content.
  defp leading_length(content) do
    leading_segments(content, 0, 0)
  end

  defp leading_segments(content, offset, consumed) do
    rest = binary_part(content, offset, byte_size(content) - offset)
    ws = byte_size(rest) - byte_size(String.trim_leading(rest))
    after_ws = binary_part(rest, ws, byte_size(rest) - ws)

    case segment_length(after_ws) do
      nil ->
        consumed

      len ->
        # The whitespace after a segment belongs to the wrapper too, so the
        # target starts at its first real byte.
        next = offset + ws + len
        tail = binary_part(content, next, byte_size(content) - next)
        trailing_ws = byte_size(tail) - byte_size(String.trim_leading(tail))
        leading_segments(content, next + trailing_ws, next + trailing_ws)
    end
  end

  # The length of a complete segment at the start of `text`, or nil.
  defp segment_length(@open <> _ = text) do
    case :binary.match(text, @close) do
      {pos, len} -> pos + len
      :nomatch -> nil
    end
  end

  defp segment_length(_text), do: nil

  # How many trailing bytes are wrapper: the mirror image — trailing
  # whitespace, a complete segment ending there, and so on, leaving the
  # whitespace *before* the first trailing segment to the wrapper as well.
  defp trailing_length(content), do: trailing_segments(content, byte_size(content), 0)

  defp trailing_segments(content, stop, consumed) do
    head = binary_part(content, 0, stop)
    ws = byte_size(head) - byte_size(String.trim_trailing(head))
    before_ws = binary_part(head, 0, byte_size(head) - ws)

    case segment_end_length(before_ws) do
      nil ->
        consumed

      len ->
        start = byte_size(before_ws) - len
        prefix = binary_part(content, 0, start)
        leading_ws = byte_size(prefix) - byte_size(String.trim_trailing(prefix))
        next = start - leading_ws
        trailing_segments(content, next, byte_size(content) - next)
    end
  end

  # The length of a complete segment that ends exactly at the end of `text`,
  # or nil. The segment's opener is the *last* `<system-reminder>` before the
  # closer, so a reminder quoted inside an earlier one cannot swallow it.
  defp segment_end_length(text) do
    if String.ends_with?(text, @close) do
      body = binary_part(text, 0, byte_size(text) - byte_size(@close))
      opener_length(body, byte_size(text), :binary.matches(body, @open))
    end
  end

  defp opener_length(_body, _total, []), do: nil

  defp opener_length(body, total, matches) do
    {pos, _len} = List.last(matches)
    # No closer may sit between this opener and the final one, or the
    # "segment" would contain a complete segment and trailing junk.
    inner = binary_part(body, pos, byte_size(body) - pos)
    if :binary.match(inner, @close) == :nomatch, do: total - pos
  end
end
