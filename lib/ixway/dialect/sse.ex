defmodule Ixway.Dialect.SSE do
  @moduledoc """
  Server-sent-events parsing for captured response copies and relay completion.

  The relay checks completion after forwarding the provider's bytes. The
  observation plane also parses captured streams. Open-list by design:
  unknown event names and unparseable data lines are preserved, not raised
  on (the wire format is verified against exactly one client build and
  churns per release).
  """

  @type event :: %{event: String.t() | nil, data: binary()}
  @type json_event :: %{event: String.t() | nil, json: map() | nil, data: binary()}

  # Every spelling of `\r?\n\r?\n` (and `\r?\n` below), written out so the
  # split runs on `:binary.split/3` instead of a regex — measurably cheaper on
  # multi-MB captured bodies. `:binary.split/3` picks the leftmost
  # match and, on a tie, the longest, which is exactly what the greedy regex
  # matched.
  @event_separators ["\r\n\r\n", "\r\n\n", "\n\r\n", "\n\n"]
  @line_separators ["\r\n", "\n"]

  @doc "Return a bounded tail starting at an event boundary."
  @spec event_tail(binary(), pos_integer()) :: binary()
  def event_tail(bytes, limit) when byte_size(bytes) <= limit, do: bytes

  def event_tail(bytes, limit) do
    # Include the three bytes that can end an LF/CRLF blank line at the cutoff.
    # A line break alone could split a multiline data field into a new event.
    start = max(byte_size(bytes) - limit - 3, 0)
    scope = {start, byte_size(bytes) - start}

    case :binary.match(bytes, @event_separators, scope: scope) do
      {at, length} ->
        rest = at + length
        binary_part(bytes, rest, byte_size(bytes) - rest)

      :nomatch ->
        ""
    end
  end

  @doc "Splits a complete SSE byte stream into events."
  @spec parse(binary()) :: [event()]
  def parse(binary) when is_binary(binary) do
    binary
    |> :binary.split(@event_separators, [:global])
    |> Enum.map(&parse_block/1)
    |> Enum.reject(&is_nil/1)
  end

  @doc "Match a dispatched event, skipping blocks without a candidate marker and the unfinished tail."
  @spec any_complete?(binary(), [binary()], (event() -> boolean())) :: boolean()
  def any_complete?(bytes, markers, predicate) do
    candidates = :binary.compile_pattern(markers)

    if :binary.match(bytes, candidates) == :nomatch do
      false
    else
      bytes
      |> :binary.split(@event_separators, [:global])
      |> Enum.drop(-1)
      |> Enum.any?(&matching_block?(&1, candidates, predicate))
    end
  end

  defp matching_block?(block, candidates, predicate) do
    with true <- :binary.match(block, candidates) != :nomatch,
         %{} = event <- parse_block(block),
         do: predicate.(event),
         else: (_ -> false)
  end

  @doc "Parses each event's `data` as JSON where possible; `json` is nil when it is not JSON."
  @spec parse_json(binary()) :: [json_event()]
  def parse_json(binary) do
    for %{event: event, data: data} <- parse(binary) do
      case Jason.decode(data) do
        {:ok, json} when is_map(json) -> %{event: event, json: json, data: data}
        _ -> %{event: event, json: nil, data: data}
      end
    end
  end

  # The SSE spec strips exactly one leading space after the colon.
  defp strip_one_space(" " <> rest), do: rest
  defp strip_one_space(value), do: value

  defp parse_block(block) do
    lines = block |> :binary.split(@line_separators, [:global]) |> Enum.reject(&(&1 == ""))

    {event, data_lines} =
      Enum.reduce(lines, {nil, []}, fn line, {event, data} ->
        cond do
          String.starts_with?(line, "event:") ->
            {line |> binary_part(6, byte_size(line) - 6) |> strip_one_space(), data}

          String.starts_with?(line, "data:") ->
            {event, [line |> binary_part(5, byte_size(line) - 5) |> strip_one_space() | data]}

          true ->
            # Comments (`:`) and unknown fields are ignored per the SSE spec.
            {event, data}
        end
      end)

    case data_lines do
      [] -> nil
      [line] -> %{event: event, data: line}
      lines -> %{event: event, data: lines |> Enum.reverse() |> Enum.join("\n")}
    end
  end
end
