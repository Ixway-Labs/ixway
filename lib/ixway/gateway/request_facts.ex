defmodule Ixway.Gateway.RequestFacts do
  @moduledoc """
  Versioned request demand, projected once before routing and retained for dispatch.

  This walks protocol containers, never tool schemas or text looking for words
  that resemble capabilities. The work budget bounds nodes and nesting. A scan
  limit is explicit unknown demand, not proof that a capability is absent.
  Legacy routing consumes the positive capabilities; strict policies must also
  require a complete projection. Raw request and stored-byte identities are
  unaffected.

  `stored_state` marks a Responses request that continues context a provider
  stored: a `previous_response_id`, a `conversation`, or an `item_reference`
  input item. Only a backend that speaks the Responses API natively holds that
  context; a translated backend would receive the new turn alone. It is read
  from the top level and the `input` list, never from the bounded walk, so a
  long conversation cannot hide it behind the scan limit.
  """

  alias Ixway.Dialect.Responses

  @containers ~w(messages input content)
  @state_keys ~w(previous_response_id conversation container)
  @tool_types ~w(tool_use tool_result function_call function_call_output custom_tool_call custom_tool_call_output)
  @image_types ~w(image image_url input_image)
  @audio_types ~w(audio input_audio audio_url)

  @doc "Extracts demand from protocol containers and reports whether the bounded scan completed."
  @spec project(body :: term(), opts :: keyword()) :: map()
  def project(body, opts \\ [])

  def project(%{} = body, opts) do
    state =
      walk(
        body,
        %{
          remaining: Keyword.get(opts, :max_nodes, 4_096),
          caps: [],
          unknown: [],
          nonportable: false
        },
        0
      )

    unknown = Enum.uniq(state.unknown)

    references = state_references(body)

    controls = %{
      state_references: references,
      reasoning: Map.take(body, ~w(reasoning reasoning_effort thinking)),
      structured_output: format(nested(body["text"], "format") || body["response_format"]),
      max_output_tokens: output_bound(body),
      context_limit: nested(body["options"], "num_ctx")
    }

    {controls, unknown} = bounded_controls(controls, unknown)

    Map.merge(controls, %{
      version: 1,
      status: status(unknown),
      unknown: unknown,
      dialect: Keyword.get(opts, :dialect, :unknown),
      required_capabilities: Enum.filter([:tools, :vision, :audio], &(&1 in state.caps)),
      nonportable_history: state.nonportable,
      input_bytes: Keyword.get(opts, :input_bytes),
      protocol_fidelity: %{
        stream: body["stream"] == true,
        stateful: Map.has_key?(body, "previous_response_id")
      },
      stored_state: stored_reference?(references)
    })
  end

  def project(_body, _opts) do
    %{
      version: 1,
      status: :unknown,
      unknown: [:invalid_body],
      required_capabilities: [],
      stored_state: false
    }
  end

  @doc """
  True when the body continues provider-stored context: a non-null
  `previous_response_id` or `conversation`, or an `item_reference` in `input`.
  """
  @spec stored_state?(body :: term()) :: boolean()
  def stored_state?(%{} = body) do
    not is_nil(body["previous_response_id"]) or not is_nil(body["conversation"]) or
      item_reference?(body["input"])
  end

  def stored_state?(_body), do: false

  # `project/2` reads `stored_state` from the references, so `input` is
  # scanned once per projection.
  defp stored_reference?(references),
    do:
      not is_nil(references["previous_response_id"]) or
        not is_nil(references["conversation"]) or Map.has_key?(references, "item_reference")

  defp state_references(body) do
    references = Map.take(body, @state_keys)

    if item_reference?(body["input"]),
      do: Map.put(references, "item_reference", true),
      else: references
  end

  defp item_reference?(input) when is_list(input),
    do: Enum.any?(input, &Responses.item_reference?/1)

  defp item_reference?(_input), do: false

  defp status([]), do: :complete
  defp status(unknown), do: if(:scan_limit in unknown, do: :truncated, else: :unknown)

  defp nested(%{} = value, key), do: value[key]
  defp nested(_value, _key), do: nil

  defp output_bound(body) do
    values =
      Map.take(
        body,
        ~w(max_output_tokens max_completion_tokens max_tokens max_new_tokens num_predict)
      )
      |> Map.values()

    values =
      if is_map(body["options"]) and Map.has_key?(body["options"], "num_predict"),
        do: [body["options"]["num_predict"] | values],
        else: values

    if values != [] and Enum.all?(values, &(is_integer(&1) and &1 > 0)),
      do: Enum.max(values),
      else: nil
  end

  defp format(%{} = value), do: Map.take(value, ~w(type name strict))
  defp format(value), do: value

  defp bounded_controls(controls, unknown) do
    if :erlang.external_size(controls) <= 4_096 do
      {controls, unknown}
    else
      {Map.new(controls, fn {key, _} -> {key, :unknown} end), [:control_limit | unknown]}
    end
  end

  defp walk(_value, %{remaining: remaining} = state, _depth) when remaining <= 0,
    do: %{state | unknown: [:scan_limit | state.unknown]}

  defp walk(_value, state, depth) when depth > 32,
    do: %{state | unknown: [:scan_limit | state.unknown]}

  defp walk(%{} = value, state, depth) do
    state = %{state | remaining: state.remaining - 1}
    caps = demand(value)

    nonportable =
      value["type"] in ~w(reasoning thinking redacted_thinking) or
        Map.has_key?(value, "encrypted_content") or Map.has_key?(value, "signature")

    state = %{
      state
      | caps: Enum.uniq(caps ++ state.caps),
        nonportable: state.nonportable or nonportable
    }

    Enum.reduce_while(@containers, state, fn key, state ->
      next = walk_container(value[key], state, depth + 1)
      if next.remaining <= 0, do: {:halt, next}, else: {:cont, next}
    end)
  end

  defp walk(values, state, depth) when is_list(values) do
    Enum.reduce_while(values, state, fn value, state ->
      next = walk(value, state, depth + 1)

      if next.remaining <= 0,
        do: {:halt, %{next | unknown: [:scan_limit | next.unknown]}},
        else: {:cont, next}
    end)
  end

  defp walk(_value, state, _depth), do: %{state | remaining: state.remaining - 1}

  defp walk_container(nil, state, _depth), do: state
  defp walk_container(value, state, depth), do: walk(value, state, depth)

  defp demand(value) do
    tools = value["tools"]
    calls = value["tool_calls"]

    []
    |> require_cap(
      :tools,
      (is_list(tools) and tools != []) or
        (is_list(calls) and calls != []) or is_map(value["function_call"]) or
        value["role"] == "tool" or value["type"] in @tool_types
    )
    |> require_cap(:vision, value["type"] in @image_types)
    |> require_cap(:audio, value["type"] in @audio_types)
  end

  defp require_cap(caps, capability, true), do: [capability | caps]
  defp require_cap(caps, _capability, false), do: caps
end
