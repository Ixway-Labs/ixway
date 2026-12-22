defmodule Ixway.Egress.ReqLLM.Projection do
  @moduledoc """
  Projects chat history, tools and tool choices onto ReqLLM's request types.
  Preserves tool linkage and reports unsupported input through loss telemetry.
  """

  alias Ixway.Chat

  @doc "Converts system blocks and conversation turns in order, keeping tool results linked to calls."
  @spec build_context(chat :: Chat.Request.t()) :: ReqLLM.Context.t()
  def build_context(%Chat.Request{} = chat) do
    {system_messages, system_losses} = project_system(chat.system)

    # Both accumulate reversed — `Enum.reverse(chunk, acc)` reverse-prepends,
    # so the single reverse below rights the chunks' own members too — and are
    # righted once at the end. Appending with `++` per turn was quadratic in
    # the conversation length, and this runs on the request path for every
    # translated turn of an agent session that re-sends its whole history
    # (`reach.check --smells`, 2026-08-16).
    {messages, message_losses} =
      Enum.reduce(chat.messages, {[], []}, fn message, {messages, losses} ->
        {projected, new_losses} = project_message(message)
        {Enum.reverse(projected, messages), Enum.reverse(new_losses, losses)}
      end)

    # A *disabled* thinking block is carried, not dropped (see
    # `Ixway.Egress.ReqLLM`), so it is not a loss. Counting it as one would
    # report the request that honored the client's intent exactly as it
    # reports the one that ignored it.
    request_losses =
      case chat.thinking do
        nil -> []
        %{"type" => "disabled"} -> []
        _enabled -> [:thinking]
      end

    emit_losses(system_losses ++ Enum.reverse(message_losses, request_losses))
    ReqLLM.Context.new(system_messages ++ Enum.reverse(messages))
  end

  # Ingress keeps provider-specific tool types and normalizes functions to the
  # Anthropic shape (ADR-0112). A name alone does not identify a function: hosted
  # tools and client tools with provider-defined schemas also have names. Keep
  # the existing projection for Responses custom tools (ADR-0112 decision 4).
  #
  # `ReqLLM.Schema.to_json/1` returns a raw map unchanged, so field schemas
  # ride through without a NimbleOptions round trip. The one Anthropic root
  # union adjustment below leaves nested schemas intact.
  @doc "Projects supported tool schemas for the selected provider and records any losses."
  @spec project_tools(tools :: [map()] | nil, provider :: atom() | nil) :: [ReqLLM.Tool.t()]
  def project_tools(nil, _provider), do: []
  def project_tools([], _provider), do: []

  def project_tools(tools, provider) when is_list(tools) do
    Enum.flat_map(tools, fn
      %{"name" => name} = tool
      when is_binary(name) and
             (not is_map_key(tool, "type") or
                :erlang.map_get("type", tool) in ["function", "custom"]) ->
        {schema, description} = tool_schema(tool, provider)

        [
          ReqLLM.Tool.new!(
            name: name,
            description: description,
            parameter_schema: schema,
            # ixway proxies; it never executes a tool. The call is relayed to
            # the client, which owns the implementation. ReqLLM requires a
            # callback, so this one exists to be unreachable.
            callback: fn _args -> {:error, :ixway_does_not_execute_tools} end
          )
        ]

      _other ->
        emit_loss(:tool_definition)
        []
    end)
  end

  # The client's tool directive, in ReqLLM's vocabulary (ADR-0112).
  #
  # `tool_choice` used to be parsed by all three dialects and read by none:
  # accepted, answered 200, and never sent. Under the OpenAI spec a compliant
  # backend cannot answer `required` with prose, so dropping it made ixway
  # that backend — the one failure here that a caller can see without
  # counting tokens.
  #
  # ReqLLM owns the last mile: each provider renders `:required` as its own
  # wire's word (`required` on OpenAI, `{"type": "any"}` on Anthropic) and
  # rewrites the named form. The specific-tool map must carry *atom* keys —
  # that is the only shape `OpenAI.AdapterHelpers` and the Responses encoder
  # both recognize, and a string-keyed one is silently dropped.
  #
  # Unrecognized directives and requirements the projected tools cannot meet
  # resolve to nil, leaving the backend on its own default.
  @doc "Maps a choice to ReqLLM only when the projected tools can honor it."
  @spec tool_choice(choice :: map() | nil, tools :: [ReqLLM.Tool.t()]) ::
          :auto | :required | :none | map() | nil
  def tool_choice(%{"type" => "auto"}, _tools), do: :auto
  def tool_choice(%{"type" => "any"}, [_ | _]), do: :required
  def tool_choice(%{"type" => "none"}, _tools), do: :none

  def tool_choice(%{"type" => "tool", "name" => name}, tools) when is_binary(name) do
    if Enum.any?(tools, &(&1.name == name)), do: %{type: "tool", name: name}
  end

  def tool_choice(_choice, _tools), do: nil

  defp input_schema(%{"input_schema" => schema}) when is_map(schema), do: schema
  defp input_schema(_tool), do: %{"type" => "object", "properties" => %{}}

  # Anthropic accepts object properties here but rejects a root combinator.
  # Lemieux's ask_user tool uses oneOf only to require exactly one of its two
  # top-level question fields. Keep the field schemas and state that choice in
  # the description so the model still sees the constraint. The client remains
  # the authority that validates a returned tool call.
  defp tool_schema(tool, :anthropic) do
    schema = input_schema(tool)
    description = Map.get(tool, "description") || ""

    case Map.get(schema, "oneOf") do
      [%{"required" => [left]}, %{"required" => [right]}]
      when is_binary(left) and is_binary(right) ->
        emit_loss(:tool_schema_union)

        {Map.delete(schema, "oneOf"),
         description <> " Provide exactly one of #{left} or #{right}."}

      _ ->
        {schema, description}
    end
  end

  defp tool_schema(tool, _provider),
    do: {input_schema(tool), Map.get(tool, "description") || ""}

  defp project_system(nil), do: {[], []}

  defp project_system(system) when is_binary(system), do: {[ReqLLM.Context.system(system)], []}

  defp project_system(blocks) when is_list(blocks) do
    losses = if Enum.any?(blocks, &cache_control?/1), do: [:cache_control], else: []

    text =
      Enum.map_join(blocks, "\n\n", fn
        %{"text" => text} when is_binary(text) -> text
        _block -> ""
      end)

    {[ReqLLM.Context.system(text)], losses}
  end

  defp project_message(%{"role" => role, "content" => content})
       when role in ["user", "assistant"] and is_binary(content) do
    {[text_message(role, content)], []}
  end

  defp project_message(%{"role" => role, "content" => blocks})
       when role in ["user", "assistant"] and is_list(blocks) do
    parts =
      Enum.reduce(blocks, %{texts: [], calls: [], results: [], losses: []}, &collect_block/2)

    losses = Enum.reverse(parts.losses)
    text = parts.texts |> Enum.reverse() |> Enum.join("\n\n")
    calls = Enum.reverse(parts.calls)

    # A tool result answers the *previous* assistant turn, so its messages lead
    # — Anthropic carries them inside the following user message, while the
    # OpenAI shape wants them as their own `tool` messages in that position.
    results = Enum.reverse(parts.results)

    {results ++ body_message(role, text, calls), losses}
  end

  defp project_message(_message), do: {[], [:unknown_block]}

  defp collect_block(%{"type" => "text", "text" => text} = block, acc)
       when is_binary(text) do
    acc
    |> Map.update!(:texts, &[text | &1])
    |> then(fn acc ->
      if cache_control?(block), do: Map.update!(acc, :losses, &[:cache_control | &1]), else: acc
    end)
  end

  defp collect_block(%{"type" => "tool_use", "id" => id, "name" => name} = block, acc)
       when is_binary(id) and is_binary(name) do
    Map.update!(acc, :calls, &[{name, Map.get(block, "input") || %{}, [id: id]} | &1])
  end

  defp collect_block(%{"type" => "tool_result", "tool_use_id" => id} = block, acc) do
    # OpenAI's tool message has no error flag, so an errored result reaches the
    # model as ordinary output. That is a real fidelity loss and is recorded.
    acc =
      if Map.get(block, "is_error") == true,
        do: Map.update!(acc, :losses, &[:tool_result_is_error | &1]),
        else: acc

    Map.update!(acc, :results, &[ReqLLM.Context.tool_result(id, tool_result_text(block)) | &1])
  end

  defp collect_block(%{"type" => type}, acc),
    do: Map.update!(acc, :losses, &[loss_kind(type) | &1])

  defp collect_block(_block, acc), do: Map.update!(acc, :losses, &[:unknown_block | &1])

  # Anthropic allows a tool result to be a bare string or a block list.
  defp tool_result_text(%{"content" => content}) when is_binary(content), do: content

  defp tool_result_text(%{"content" => blocks}) when is_list(blocks) do
    Enum.map_join(blocks, "\n\n", fn
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      # An image tool result cannot cross into a text-only tool message.
      %{"type" => type} -> tool_result_placeholder(type)
      _block -> ""
    end)
  end

  defp tool_result_text(_block), do: ""

  defp tool_result_placeholder(type) do
    emit_loss(loss_kind(type))
    ""
  end

  defp body_message(_role, "", []), do: []

  defp body_message("assistant", text, calls),
    do: [ReqLLM.Context.assistant(text, tool_calls: calls)]

  defp body_message("user", text, _calls), do: [ReqLLM.Context.user(text)]

  defp text_message("user", text), do: ReqLLM.Context.user(text)
  defp text_message("assistant", text), do: ReqLLM.Context.assistant(text)

  defp cache_control?(block), do: is_map(block) and Map.has_key?(block, "cache_control")

  # Closed mapping — never String.to_atom/1 on wire input.
  defp loss_kind("tool_use"), do: :tool_use
  defp loss_kind("tool_result"), do: :tool_result
  defp loss_kind("image"), do: :image
  defp loss_kind("document"), do: :document
  defp loss_kind("thinking"), do: :thinking
  defp loss_kind("redacted_thinking"), do: :redacted_thinking
  defp loss_kind(_type), do: :unknown_block

  defp emit_losses(kinds) do
    kinds
    |> Enum.uniq()
    |> Enum.each(&emit_loss/1)
  end

  @doc "Counts a dropped translation feature without including request content."
  @spec emit_loss(kind :: atom()) :: :ok
  def emit_loss(kind) do
    :telemetry.execute([:ixway, :egress, :translation_loss], %{count: 1}, %{dropped: kind})
  end
end
