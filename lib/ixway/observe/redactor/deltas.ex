defmodule Ixway.Observe.Redactor.Deltas do
  @moduledoc """
  Finds the texts a stream sends in pieces, so that each is masked whole.

  A piece masked alone is a value of its own: every delta that repeats, such as
  a common word, repeats its filler, and a piece of a tool call's arguments is
  not JSON, so the masked pieces no longer join into any. `mask/2` therefore
  joins the pieces of each text, has the whole masked, and cuts the result back
  into as many pieces. A reply masked in a stream then equals the same reply
  masked in one body: in the event that repeats it at the end, and in the next
  request.

  ## Which pieces belong together

    * Anthropic Messages: the text, thinking, signature or argument pieces of
      one content block, by its `index`.
    * Chat Completions, and the older text completions: each field of a choice,
      by the choice's `index`. A tool call is told apart by its own `index`, and
      by its `id` where calls share one. This covers fields a provider added.
    * Gemini: the text parts of one candidate, by its `index`. A thought and an
      answer are different texts, and so are the texts before and after any other
      part, such as a function call. A call's arguments normally arrive whole.
      Where a client asked for them in pieces (`partialArgs`), each piece is
      masked on its own.
    * OpenAI Responses, and any other event with a `delta`: the event's type and
      every `*_index` it carries. An `item_id` counts only where there is no
      `output_index`, because some gateways send a new one with each event.

  Where this can't tell two texts apart it joins them. That masks as much, and
  costs only the match with a later copy of either.

  A text's pieces keep their sizes. Arguments that join into a JSON object or
  list are masked as that value. If it comes out at the original size, the
  pieces keep theirs; if not, it is cut into as many pieces of about the same
  length. Any other arguments are masked as text.

  ## Damaged streams

  Masked JSON keeps its field names, and with pieces missing or out of order a
  value can end up where a name was. So all streamed arguments are masked as
  text when any of these holds:

    * One call's joined arguments aren't empty and aren't a JSON object or
      list. Pieces that went to another place, such as a different `index`,
      show up this way. So does a stream cut short in the middle of a call.
    * An event's data isn't a JSON object or list, `[DONE]` aside. Empty data
      counts too.
    * The choices or tool calls aren't a list, a call or its function isn't an
      object, or a piece of arguments isn't a string. Null counts as absent.
    * A `sequence_number` isn't one more than the one before it.

  Some damage leaves no such trace: events that are swapped, lost, emptied to
  `{}` or dropped by the parser for want of a `data` field, and pieces that are
  null. Only sequence numbers can show it, and Chat Completions, Anthropic and
  some Responses streams have none. Pieces that arrive in another field or under
  another event type leave no trace even with numbers. If what is left still
  joins into JSON, a value can show as a field name. That is accepted, because a
  stream arrives in order on one connection.

  ## Token fields

  Log probabilities and token ids spell the text out again token by token, and
  a masked token is a value of its own. `mask/2` empties a list or object whose
  field name contains `logprob` or ends in `token_ids`: an empty list for a
  list, null for an object. It does so in the event, its choices, deltas,
  messages and content parts, and in objects a provider added to an event, a
  choice or a delta. It doesn't look in objects added to a message or a content
  part, nor below tools, schemas, tool input, arguments or tool results, where
  such a name is the author's. What it leaves there, and a provider's other
  names for tokens, are masked entry by entry. `without_tokens/1` does the same
  for a reply that wasn't streamed.
  """

  alias Ixway.Observe.Redactor.Positions

  @typedoc "How a joined text is masked."
  @type kind :: :text | :arguments

  @typedoc "A piece already masked, standing where the original was."
  @type masked :: {:masked, String.t()}

  @block_fields [
    {"text", :text},
    {"thinking", :text},
    {"signature", :text},
    {"partial_json", :arguments}
  ]

  # What a caller, a tool or an earlier turn wrote.
  @authored ~w(messages system input instructions prompt metadata user arguments
               tools functions tool_choice tool_calls function_call parameters
               functionCall functionResponse
               text response_format format schema input_schema output_schema json_schema)

  # A value of the wrong kind on the way to a call's arguments.
  defguardp is_odd(value, spec)
            when not is_nil(value) and
                   ((spec in [{:each, :choice}, {:each, :tool_call}] and not is_list(value)) or
                      (spec in [:tool_call, :function] and not is_map(value)) or
                      (spec == :arguments and not is_binary(value)))

  @doc """
  Replaces every streamed piece in decoded `events` with its masked one, using
  `mask` for each whole text. Everything else is still to be masked, except
  that token fields are emptied. An event that isn't JSON is given as
  `{:opaque, data}`, and the closing `[DONE]` as `:done`.
  """
  @spec mask(events :: [term()], mask :: (kind(), String.t() -> String.t())) :: [term()]
  def mask(events, mask) do
    events = Enum.map(events, &without_tokens(&1, :response))

    # The same walk collects the pieces and puts the masked ones back, so the
    # two can't disagree about where a piece is or which text it belongs to.
    {pieces, damaged?} = pieces(events)

    masked =
      Map.new(pieces, fn {{kind, _place} = text, reversed} ->
        pieces = Enum.reverse(reversed)
        kind = if damaged?, do: :text, else: kind
        {text, kind |> mask.(Enum.join(pieces)) |> cut(pieces)}
      end)

    {events, _used, _odd?} = walk(events, masked, &replace/3)
    events
  end

  @doc """
  Whether `mask/2` masks streamed arguments in these events as text, because the
  stream is damaged or cut short. They then no longer join into JSON.
  """
  @spec unreadable_arguments?(events :: [term()]) :: boolean()
  def unreadable_arguments?(events) do
    {pieces, damaged?} = pieces(events)

    damaged? and
      Enum.any?(pieces, fn {{kind, _place}, pieces} ->
        kind == :arguments and Enum.any?(pieces, &(&1 != ""))
      end)
  end

  @doc """
  Empties the token fields of a reply that wasn't streamed, by the same rule. A
  body that doesn't read as a reply, such as a tool's input, stays as it is.
  """
  @spec without_tokens(body :: term()) :: term()
  def without_tokens(body) do
    reply? =
      Positions.root(body) == :response and
        Enum.any?(~w(choices output candidates), &is_map_key(body, &1))

    if reply?, do: without_tokens(body, :response), else: body
  end

  defp pieces(events) do
    {_events, pieces, odd?} = walk(events, %{}, &collect/3)
    {pieces, odd? or gap?(events) or Enum.any?(pieces, &unreadable?/1)}
  end

  # Pieces that went astray join into something that isn't JSON.
  defp unreadable?({{:arguments, _place}, reversed}) do
    text = reversed |> Enum.reverse() |> Enum.join()
    text != "" and not match?({:ok, json} when is_map(json) or is_list(json), Jason.decode(text))
  end

  defp unreadable?(_text), do: false

  defp gap?(events) do
    numbers = for %{"sequence_number" => number} <- List.flatten(events), do: number

    numbers
    |> Enum.zip(Enum.drop(numbers, 1))
    |> Enum.any?(fn {number, next} -> not is_integer(number) or next !== number + 1 end)
  end

  defp collect(text, piece, pieces),
    do: {piece, Map.update(pieces, text, [piece], &[piece | &1])}

  defp replace(text, _piece, masked) do
    Map.get_and_update!(masked, text, fn [next | rest] -> {{:masked, next}, rest} end)
  end

  defp walk(events, acc, fun) do
    {events, state} =
      Enum.map_reduce(
        events,
        %{acc: acc, fun: fun, places: %{}, calls: %{}, texts: %{}, odd?: false},
        &event/2
      )

    {events, state.acc, state.odd?}
  end

  defp event(events, state) when is_list(events), do: Enum.map_reduce(events, state, &event/2)

  defp event(%{"type" => "content_block_delta", "delta" => %{} = delta} = event, state) do
    {place, state} = place(state, :block, event["index"])

    {delta, state} =
      Enum.reduce(@block_fields, {delta, state}, fn {field, kind}, {delta, state} ->
        case delta do
          %{^field => piece} when is_binary(piece) ->
            {place, state} = place(state, place, field)
            {piece, state} = piece(piece, kind, place, state)
            {Map.put(delta, field, piece), state}

          %{^field => odd} when kind == :arguments and not is_nil(odd) ->
            {delta, %{state | odd?: true}}

          _other ->
            {delta, state}
        end
      end)

    {%{event | "delta" => delta}, state}
  end

  defp event(%{} = event, state) do
    {event, state} = choices(event, state)
    {event, state} = candidates(event, state)
    delta(event, state)
  end

  defp event(:done, state), do: {:done, state}
  defp event(other, state), do: {other, %{state | odd?: true}}

  defp choices(%{"choices" => choices} = event, state) do
    {place, state} = place(state, :root, "choices")
    {choices, state} = leaves(choices, {:each, :choice}, place, state)
    {%{event | "choices" => choices}, state}
  end

  defp choices(event, state), do: {event, state}

  defp candidates(%{"candidates" => candidates} = event, state) when is_list(candidates) do
    {place, state} = place(state, :root, "candidates")

    {candidates, {_count, state}} =
      Enum.map_reduce(candidates, {0, state}, fn candidate, {position, state} ->
        {candidate, state} = candidate(candidate, position, place, state)
        {candidate, {position + 1, state}}
      end)

    {%{event | "candidates" => candidates}, state}
  end

  defp candidates(event, state), do: {event, state}

  # Gemini leaves out an `index` of 0.
  defp candidate(%{"content" => %{"parts" => parts}} = candidate, position, place, state)
       when is_list(parts) do
    {place, state} = place(state, place, Map.get(candidate, "index", position))
    {parts, state} = Enum.map_reduce(parts, state, &part(&1, place, &2))
    {put_in(candidate["content"]["parts"], parts), state}
  end

  defp candidate(other, _position, _place, state), do: {other, state}

  defp part(%{"text" => text} = part, candidate, state) when is_binary(text) do
    {thought?, count} = Map.get(state.texts, candidate, {nil, 0})
    now? = part["thought"] == true
    count = if now? == thought?, do: count, else: count + 1
    {place, state} = place(state, candidate, count)
    {text, state} = piece(text, :text, place, state)
    {%{part | "text" => text}, put_in(state.texts[candidate], {now?, count})}
  end

  defp part(part, candidate, state) do
    {_thought?, count} = Map.get(state.texts, candidate, {nil, 0})
    {part, put_in(state.texts[candidate], {nil, count})}
  end

  defp delta(%{"delta" => delta} = event, state) do
    {place, state} = place(state, :event, {event["type"], position(event)})
    {delta, state} = leaves(delta, Positions.field(:response, event, "delta"), place, state)
    {%{event | "delta" => delta}, state}
  end

  defp delta(event, state), do: {event, state}

  defp position(event) do
    indexes = Map.filter(event, fn {field, _value} -> String.ends_with?(field, "_index") end)
    if is_map_key(indexes, "output_index"), do: indexes, else: {indexes, event["item_id"]}
  end

  # Every string below a streamed field is a piece of something, except what
  # `Positions` keeps there. An id or a type isn't sent in pieces, so it stays
  # one value, which a later copy of it still equals.
  defp leaves(odd, spec, place, state) when is_odd(odd, spec),
    do: leaves(odd, :mask, place, %{state | odd?: true})

  defp leaves(map, spec, place, state) when is_map(map) do
    {fields, state} =
      Enum.map_reduce(map, state, fn {field, inner}, state ->
        if field in ["id", "type"] do
          {{field, inner}, state}
        else
          {place, state} = place(state, place, field)
          {inner, state} = leaves(inner, Positions.field(spec, map, field), place, state)
          {{field, inner}, state}
        end
      end)

    {Map.new(fields), state}
  end

  defp leaves(list, spec, place, state) when is_list(list) do
    inner = if match?({:each, _inner}, spec), do: elem(spec, 1), else: :mask

    {list, {_count, state}} =
      Enum.map_reduce(list, {0, state}, fn entry, {position, state} ->
        {which, state} = which(entry, inner, position, place, state)
        {place, state} = place(state, place, which)
        {entry, state} = leaves(entry, inner, place, state)
        {entry, {position + 1, state}}
      end)

    {list, state}
  end

  defp leaves(other, {:each, spec}, place, state), do: leaves(other, spec, place, state)

  defp leaves(piece, spec, place, state) when is_binary(piece) do
    cond do
      spec == :id or Positions.keep?(spec, piece) -> {piece, state}
      spec == :arguments -> piece(piece, :arguments, place, state)
      true -> piece(piece, :text, place, state)
    end
  end

  defp leaves(other, _spec, _place, state), do: {other, state}

  defp piece(piece, kind, place, state) do
    {piece, acc} = state.fun.({kind, place}, piece, state.acc)
    {piece, %{state | acc: acc}}
  end

  # Which entry of a list this is. Some providers send every parallel tool call
  # with the same `index`, or with none, and tell them apart only by `id`. A new
  # id counts when a function name comes with it: a call names its function
  # where it starts, while some servers put a fresh id on every piece.
  defp which(%{} = entry, :tool_call, position, place, state) do
    index = Map.get(entry, "index", position)
    {slot, state} = place(state, place, index)
    current = state.calls[slot]
    id = entry["id"]

    if id != current and is_binary(id) and id != "" and
         (named?(entry) or is_map_key(state.places, {slot, id})) do
      {_seen, state} = place(state, slot, id)
      {{index, id}, put_in(state.calls[slot], id)}
    else
      {{index, current}, state}
    end
  end

  defp which(%{"index" => index}, _spec, _position, _place, state), do: {index, state}
  defp which(_entry, _spec, position, _place, state), do: {position, state}

  defp named?(%{"function" => %{"name" => name}}), do: is_binary(name) and name != ""
  defp named?(%{"custom" => %{"name" => name}}), do: is_binary(name) and name != ""
  defp named?(_call), do: false

  # Numbers the places in the order they are met, so that a deeply nested one
  # costs no more to look up than the one it is in.
  defp place(state, parent, name) do
    case state.places do
      %{{^parent, ^name} => place} -> {place, state}
      places -> {map_size(places), put_in(state.places[{parent, name}], map_size(places))}
    end
  end

  # Masked text has the size of the original and is ASCII, so it can be cut
  # where the original was. Arguments masked as JSON can come out at another
  # size, and are then cut into pieces of about the same length.
  defp cut(masked, pieces) do
    sizes = Enum.map(pieces, &byte_size/1)

    if byte_size(masked) == Enum.sum(sizes),
      do: cut_at(masked, sizes),
      else: cut_evenly(masked, length(sizes))
  end

  defp cut_at(_masked, []), do: []

  defp cut_at(masked, [size | sizes]) do
    <<piece::binary-size(^size), rest::binary>> = masked
    [piece | cut_at(rest, sizes)]
  end

  defp cut_evenly(masked, count) do
    characters = String.graphemes(masked)
    size = max(div(length(characters), count), 1)
    {pieces, rest} = characters |> Enum.chunk_every(size) |> Enum.split(count - 1)
    pieces = Enum.map(pieces ++ [Enum.concat(rest)], &Enum.join/1)
    pieces ++ List.duplicate("", count - length(pieces))
  end

  # Only what the provider wrote is searched, from the event down.
  defp without_tokens(rest, :author), do: rest

  defp without_tokens(map, spec) when is_map(map) do
    Map.new(map, fn {field, inner} ->
      cond do
        not token_field?(field) -> {field, without_tokens(inner, below(spec, map, field))}
        is_list(inner) -> {field, []}
        is_map(inner) -> {field, nil}
        true -> {field, inner}
      end
    end)
  end

  defp without_tokens(list, spec) when is_list(list),
    do: Enum.map(list, &without_tokens(&1, spec))

  defp without_tokens(leaf, _spec), do: leaf

  defp token_field?(field) do
    field = String.downcase(field)
    String.contains?(field, "logprob") or String.ends_with?(field, "token_ids")
  end

  defp below(_spec, _map, field) when field in @authored, do: :author
  defp below(:vendor, _map, _field), do: :vendor

  # A tool result has `content` and `summary` too, and those came from the tool.
  defp below(:block, map, field) do
    if field in ["content", "summary"] and
         (map["type"] == "reasoning" or Positions.field(:block, map, field) == {:each, :block}),
       do: :block,
       else: :author
  end

  defp below(spec, map, field) do
    case Positions.field(spec, map, field) do
      {:each, inner} when inner in [:response, :choice, :block] -> inner
      inner when inner in [:response, :choice, :block, :delta] -> inner
      :mask -> :vendor
      _other -> :author
    end
  end
end
