defmodule Ixway.PromptCache.Splicer do
  @moduledoc """
  Position-preserving JSON edits for provider prompt-cache markers.

  The scanner constructs positions only. It never re-encodes the request, so
  bytes outside the returned insertion/removal spans remain byte-identical.
  """

  @type marker :: %{start: non_neg_integer(), len: non_neg_integer(), kind: :turn | :protected}

  @doc "Finds byte ranges eligible for cache edits in a request body."
  @spec scan(binary()) ::
          {:ok,
           %{
             markers: [marker()],
             last_tool: map() | nil,
             root_close: non_neg_integer(),
             root_has_members: boolean(),
             top_level_keys: [String.t()],
             openai_prefix: map() | nil,
             openai_breakpoints: non_neg_integer()
           }}
          | :error
  def scan(body) when is_binary(body) do
    {root, pos} = value(body, skip_ws(body, 0), [])
    pos = skip_ws(body, pos)

    if pos == byte_size(body) and root.type == :object do
      markers = markers(root)

      {:ok,
       %{
         markers: markers,
         last_tool: last_tool(root),
         root_close: root.close,
         root_has_members: root.members != [],
         top_level_keys: Enum.map(root.members, & &1.key),
         openai_prefix: openai_prefix(root, body),
         openai_breakpoints: count_key(root, "prompt_cache_breakpoint")
       }}
    else
      :error
    end
  rescue
    e in [ArgumentError, MatchError, CaseClauseError, FunctionClauseError] ->
      _ = e
      :error
  end

  @doc "Applies the planned byte replacements while preserving untouched request bytes."
  @spec splice(binary(), [{map(), iodata()}]) :: binary()
  def splice(body, edits) do
    {pieces, cursor} =
      edits
      |> Enum.sort_by(fn {%{start: start}, _} -> start end)
      |> Enum.reduce({[], 0}, fn {%{start: start, len: len}, replacement}, {pieces, cursor} ->
        if start < cursor, do: raise(ArgumentError, "overlapping prompt-cache edits")
        {[replacement, binary_part(body, cursor, start - cursor) | pieces], start + len}
      end)

    IO.iodata_to_binary(
      Enum.reverse([binary_part(body, cursor, byte_size(body) - cursor) | pieces])
    )
  end

  defp markers(node), do: markers(node, []) |> Enum.sort_by(& &1.start)

  defp markers(%{type: :object, members: members}, acc) do
    Enum.reduce(members, acc, fn member, acc ->
      acc =
        if member.key == "cache_control" do
          [
            %{
              start: member.delete_start,
              len: member.delete_stop - member.delete_start,
              kind: marker_kind(member.path)
            }
            | acc
          ]
        else
          acc
        end

      markers(member.value, acc)
    end)
  end

  defp markers(%{type: :array, items: items}, acc),
    do: Enum.reduce(items, acc, &markers/2)

  defp markers(_node, acc), do: acc

  defp marker_kind(["messages", message_index, "content", block_index, "cache_control"])
       when is_integer(message_index) and is_integer(block_index),
       do: :turn

  defp marker_kind(_path), do: :protected

  defp last_tool(%{type: :object, members: members}) do
    case Enum.find(members, &(&1.key == "tools")) do
      %{value: %{type: :array, items: items}} ->
        items
        |> Enum.filter(&(&1.type == :object))
        |> List.last()

      _ ->
        nil
    end
  end

  # The first developer message is the only prefix we can mark without
  # guessing whether later conversation content will be reused. A supported
  # input_text block keeps the edit byte-local and leaves the client suffix
  # untouched. OpenAI's own tokenizer remains the cacheability authority.
  defp openai_prefix(%{type: :object, members: members}, body) do
    with %{value: %{type: :array, items: [first | _]}} <-
           Enum.find(members, &(&1.key == "input")),
         %{type: :object, members: message} <- first,
         "developer" <- member_string(message, "role", body),
         %{value: %{type: :array, items: blocks}} <-
           Enum.find(message, &(&1.key == "content")),
         true <- blocks != [] and Enum.all?(blocks, &input_text?(&1, body)),
         %{type: :object, members: block_members} = block <- List.last(blocks) do
      text_bytes =
        Enum.reduce(blocks, 0, fn %{members: block_members}, total ->
          total + byte_size(member_string(block_members, "text", body))
        end)

      %{close: block.close, members: block_members, text_bytes: text_bytes}
    else
      _ -> nil
    end
  end

  defp input_text?(%{type: :object, members: members}, body),
    do:
      member_string(members, "type", body) == "input_text" and
        is_binary(member_string(members, "text", body))

  defp input_text?(_, _body), do: false

  defp member_string(members, key, body) do
    case Enum.find(members, &(&1.key == key)) do
      %{value: %{type: :string, start: start, stop: stop}} ->
        body |> binary_part(start, stop - start) |> Jason.decode!()

      _ ->
        nil
    end
  end

  defp count_key(%{type: :object, members: members}, key) do
    Enum.reduce(members, 0, fn member, count ->
      count + if(member.key == key, do: 1, else: 0) + count_key(member.value, key)
    end)
  end

  defp count_key(%{type: :array, items: items}, key),
    do: Enum.reduce(items, 0, &(count_key(&1, key) + &2))

  defp count_key(_, _key), do: 0

  defp value(body, pos, path) do
    pos = skip_ws(body, pos)

    case :binary.at(body, pos) do
      ?{ -> object(body, pos, path)
      ?[ -> array(body, pos, path)
      ?" -> scalar(body, pos, string_stop(body, pos + 1), :string)
      _ -> scalar(body, pos, scalar_stop(body, pos), :scalar)
    end
  end

  defp scalar(_body, start, stop, type), do: {%{type: type, start: start, stop: stop}, stop}

  defp object(body, start, path) do
    pos = skip_ws(body, start + 1)

    if :binary.at(body, pos) == ?} do
      {%{type: :object, start: start, stop: pos + 1, close: pos, members: []}, pos + 1}
    else
      {members, stop} = object_members(body, pos, path, [], nil)
      members = finalize_deletions(Enum.reverse(members))
      {%{type: :object, start: start, stop: stop, close: stop - 1, members: members}, stop}
    end
  end

  defp object_members(body, member_start, path, members, comma_pos) do
    ?" = :binary.at(body, member_start)
    key_stop = string_stop(body, member_start + 1)
    key = body |> binary_part(member_start, key_stop - member_start) |> Jason.decode!()
    colon = skip_ws(body, key_stop)
    ?: = :binary.at(body, colon)
    value_start = skip_ws(body, colon + 1)
    {node, value_stop} = value(body, value_start, path ++ [key])

    member = %{
      key: key,
      path: path ++ [key],
      value: node,
      start: member_start,
      stop: value_stop,
      prefix_start: comma_pos || member_start
    }

    pos = skip_ws(body, value_stop)

    case :binary.at(body, pos) do
      ?} ->
        {[member | members], pos + 1}

      ?, ->
        next_start = skip_ws(body, pos + 1)
        object_members(body, next_start, path, [member | members], pos)
    end
  end

  defp finalize_deletions(members) do
    Enum.with_index(members)
    |> Enum.map(fn {member, index} ->
      {delete_start, delete_stop} =
        cond do
          index > 0 -> {member.prefix_start, member.stop}
          length(members) > 1 -> {member.start, Enum.at(members, 1).start}
          true -> {member.start, member.stop}
        end

      Map.merge(member, %{delete_start: delete_start, delete_stop: delete_stop})
    end)
  end

  defp array(body, start, path) do
    pos = skip_ws(body, start + 1)

    if :binary.at(body, pos) == ?] do
      {%{type: :array, start: start, stop: pos + 1, items: []}, pos + 1}
    else
      {items, stop} = array_items(body, pos, path, 0, [])
      {%{type: :array, start: start, stop: stop, items: Enum.reverse(items)}, stop}
    end
  end

  defp array_items(body, pos, path, index, items) do
    {node, stop} = value(body, pos, path ++ [index])
    pos = skip_ws(body, stop)

    case :binary.at(body, pos) do
      ?] -> {[node | items], pos + 1}
      ?, -> array_items(body, skip_ws(body, pos + 1), path, index + 1, [node | items])
    end
  end

  defp string_stop(body, pos) do
    case :binary.at(body, pos) do
      ?" -> pos + 1
      ?\\ -> string_stop(body, pos + 2)
      _ -> string_stop(body, pos + 1)
    end
  end

  defp scalar_stop(body, pos) do
    if pos == byte_size(body) or :binary.at(body, pos) in ~c(,}] \t\n\r),
      do: pos,
      else: scalar_stop(body, pos + 1)
  end

  defp skip_ws(body, pos) do
    if pos < byte_size(body) and :binary.at(body, pos) in ~c( \t\n\r),
      do: skip_ws(body, pos + 1),
      else: pos
  end
end
