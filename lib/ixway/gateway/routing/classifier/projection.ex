defmodule Ixway.Gateway.Routing.Classifier.Projection do
  @moduledoc false

  # The raw ingress shapes are deliberately projected here rather than through
  # `Dialect.parse_request/1`: the routing question must preserve the user
  # turn boundaries, while the normalized request may join developer text and
  # convert tool traffic into a different dialect's block vocabulary.

  alias Ixway.Dialect.Responses

  @doc "Extracts nonempty user text in turn order from the ingress shape."
  @spec user_texts(map()) :: [String.t()]
  def user_texts(%{"messages" => messages}) when is_list(messages) do
    messages
    |> Enum.filter(&match?(%{"role" => "user"}, &1))
    |> Enum.map(&text(&1["content"]))
    |> Enum.reject(&(&1 == ""))
  end

  def user_texts(%{"input" => input}), do: input |> input_items() |> user_items()
  def user_texts(_body), do: []

  @doc "Projects tool outputs and their error indicators from the original conversation."
  @spec tool_results(map()) :: [%{text: String.t(), is_error: boolean()}]
  def tool_results(%{"messages" => messages}) when is_list(messages) do
    messages
    |> Enum.flat_map(fn
      %{"role" => "tool", "content" => content} ->
        [%{text: text(content), is_error: false}]

      %{"role" => "user", "content" => content} when is_list(content) ->
        Enum.flat_map(content, fn
          %{"type" => "tool_result"} = result ->
            [%{text: text(result["content"]), is_error: result["is_error"] == true}]

          _ ->
            []
        end)

      _ ->
        []
    end)
    |> Enum.reject(&(&1.text == ""))
  end

  def tool_results(%{"input" => input}) do
    input
    |> input_items()
    |> Enum.flat_map(fn
      %{"type" => type, "output" => output}
      when type in ["function_call_output", "custom_tool_call_output"] ->
        [%{text: text(output), is_error: false}]

      _ ->
        []
    end)
    |> Enum.reject(&(&1.text == ""))
  end

  def tool_results(_body), do: []

  defp user_items(items) do
    items
    |> Enum.flat_map(fn
      %{"type" => "message", "role" => "user", "content" => content} ->
        [text(content)]

      %{"role" => "user", "content" => content} = item ->
        if Responses.untyped_message?(item), do: [text(content)], else: []

      _ ->
        []
    end)
    |> Enum.reject(&(&1 == ""))
  end

  defp input_items(input) when is_binary(input),
    do: [%{"type" => "message", "role" => "user", "content" => input}]

  defp input_items(input) when is_list(input), do: input
  defp input_items(_input), do: []

  defp text(text) when is_binary(text), do: text
  defp text(parts) when is_list(parts), do: Enum.map_join(parts, "\n", &part_text/1)
  defp text(_value), do: ""

  defp part_text(%{"type" => type, "text" => text})
       when type in ["text", "input_text", "output_text"] and is_binary(text), do: text

  defp part_text(_part), do: ""
end
