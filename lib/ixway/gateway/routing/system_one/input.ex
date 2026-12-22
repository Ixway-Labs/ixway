defmodule Ixway.Gateway.Routing.SystemOne.Input do
  @moduledoc """
  Whether a request's ask can stand for its task, shared by the live strategy
  and the judge's projection.

  The judge reads text: the opening and latest asks
  (`Ixway.Gateway.Routing.Classifier.Ask`). A conversation that carries an
  image, audio or a file asks about something the judge cannot see, so it
  abstains even when its text-only ask matches an earlier judgment.

  Media can only sit in the conversation's content parts, so only those are
  looked at: each message or input item, its content parts, and the parts of
  a tool result one level down. Tool definitions and the rest of the body are
  never walked. A body's size does not refuse it; a conversation with more
  than #{50_000} parts does, to keep the request path bounded.

  Revision 1 walked every JSON node and refused past 2,048 of them, which
  refused most agent sessions once their history grew.
  """
  alias Ixway.Gateway.Routing.Classifier.Ask

  @media ~w(image image_url input_image input_audio audio video document input_file)
  @max_parts 50_000

  @doc "Identifies the projection rules shared by the router and judge."
  @spec revision() :: String.t()
  def revision, do: "system-one-input@2"

  @doc "Extracts the text ask when it can represent the task, abstaining on unsupported content."
  @spec ask(term()) :: {:ok, Ask.t()} | :error
  def ask(body) when is_map(body) do
    case body |> conversation() |> parts(@max_parts, &item/2) do
      {:ok, _left} -> Ask.from_body(body)
      :unsupported -> :error
    end
  end

  def ask(_body), do: :error

  defp conversation(%{"messages" => messages}) when is_list(messages), do: messages
  defp conversation(%{"input" => input}) when is_list(input), do: input
  defp conversation(_body), do: []

  defp item(_value, left) when left <= 0, do: :unsupported
  defp item(%{"type" => type}, _left) when type in @media, do: :unsupported

  defp item(%{} = item, left),
    do: item |> parts() |> parts(left - 1, &part/2)

  defp item(_value, left), do: {:ok, left - 1}

  # A content part, and the parts of a tool result inside it.
  defp part(_value, left) when left <= 0, do: :unsupported
  defp part(%{"type" => type}, _left) when type in @media, do: :unsupported
  defp part(%{} = part, left), do: part |> parts() |> parts(left - 1, &leaf/2)
  defp part(_value, left), do: {:ok, left - 1}

  defp leaf(_value, left) when left <= 0, do: :unsupported
  defp leaf(%{"type" => type}, _left) when type in @media, do: :unsupported
  defp leaf(_value, left), do: {:ok, left - 1}

  defp parts(%{} = value), do: list(value["content"]) ++ list(value["output"])

  defp parts(values, left, check) do
    Enum.reduce_while(values, {:ok, left}, fn value, {:ok, left} ->
      case check.(value, left) do
        {:ok, next} -> {:cont, {:ok, next}}
        :unsupported -> {:halt, :unsupported}
      end
    end)
  end

  defp list(values) when is_list(values), do: values
  defp list(_value), do: []
end
