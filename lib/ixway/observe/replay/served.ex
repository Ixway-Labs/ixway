defmodule Ixway.Observe.Replay.Served do
  @moduledoc """
  The provider's own account of what served a response, read from a response
  object (ADR-0295).

  A provider names the model that answered (`model`, Gemini `modelVersion`),
  the response it minted (`id`, Gemini `responseId`), OpenAI's
  `system_fingerprint` for the backend configuration, and the service tier
  it ran under. Each assembler hands this module the object that carries
  them on its wire; this module only copies them.

  Values are copied verbatim and only when the object carries them. A later
  object replaces an earlier value, so a terminal event wins over a created
  event. Nothing here is defaulted from what Ixway dispatched: an absent
  value stays `nil`, and settlement records that absence as a fact.
  """

  alias Ixway.Observe.Replay.Response

  @openai_keys [
    {"model", :model},
    {"id", :id},
    {"system_fingerprint", :config_fingerprint},
    {"service_tier", :service_tier}
  ]

  @gemini_keys [
    {"modelVersion", :model},
    {"responseId", :id}
  ]

  @doc "Copies OpenAI-shaped served fields (`model`, `id`, `system_fingerprint`, `service_tier`)."
  @spec put(response :: Response.t(), object :: term()) :: Response.t()
  def put(%Response{} = response, %{} = object), do: copy(response, object, @openai_keys)
  def put(%Response{} = response, _object), do: response

  @doc "Copies Gemini served fields (`modelVersion`, `responseId`)."
  @spec put_gemini(response :: Response.t(), object :: term()) :: Response.t()
  def put_gemini(%Response{} = response, %{} = object), do: copy(response, object, @gemini_keys)
  def put_gemini(%Response{} = response, _object), do: response

  @doc "Copies the served tier one field at a time, for wires that nest it (Anthropic `usage`)."
  @spec put_service_tier(response :: Response.t(), tier :: term()) :: Response.t()
  def put_service_tier(%Response{} = response, nil), do: response
  def put_service_tier(%Response{} = response, tier), do: %{response | service_tier: tier}

  @doc """
  Copies the conversation a Responses object says the response belonged to.

  OpenAI's Responses API returns `"conversation": {"id": "conv_..."}` on the
  response object when the response was added to a conversation, and
  `null` or nothing otherwise. Only that documented object shape is read; a
  request's own `conversation` parameter never reaches this function.
  """
  @spec put_conversation(response :: Response.t(), object :: term()) :: Response.t()
  def put_conversation(%Response{} = response, %{"conversation" => %{"id" => id}})
      when not is_nil(id),
      do: %{response | conversation_id: id}

  def put_conversation(%Response{} = response, _object), do: response

  @doc "Copies served fields from every JSON object in a parsed event list, in order."
  @spec from_events(response :: Response.t(), events :: [Ixway.Dialect.SSE.json_event()]) ::
          Response.t()
  def from_events(%Response{} = response, events) when is_list(events) do
    Enum.reduce(events, response, fn
      %{json: %{} = object}, acc -> put(acc, object)
      _event, acc -> acc
    end)
  end

  defp copy(response, object, keys) do
    Enum.reduce(keys, response, fn {wire, field}, acc ->
      case Map.get(object, wire) do
        nil -> acc
        value -> Map.put(acc, field, value)
      end
    end)
  end
end
