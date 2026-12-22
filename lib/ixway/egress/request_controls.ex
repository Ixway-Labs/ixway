defmodule Ixway.Egress.RequestControls do
  @moduledoc """
  Projects client generation controls onto ReqLLM's provider options.

  Unknown effort values and controls without a supported representation are
  recorded as translation losses rather than sent as invalid provider options.
  Client controls override backend defaults, including explicit `false` and
  `service_tier: "default"`. OpenAI/Codex service tiers must survive Chat
  translation: dropping them silently turned a requested fast turn into an
  ordinary one even when the subscription and model supported it.
  """

  alias Ixway.Chat.Request
  alias ReqLLM.Provider.Reasoning

  @efforts ~w(none minimal low medium high xhigh max default)

  @doc "Applies supported client generation controls over provider defaults, retaining explicit false and zero values."
  @spec apply(keyword(), Request.t(), atom(), LLMDB.Model.t()) :: keyword()
  def apply(opts, chat, provider, model) do
    opts
    |> effort(chat, model)
    |> service_tier(chat.ext, provider)
    |> format(chat.ext, provider)
    |> parallel(chat.ext, provider, chat.stream)
  end

  defp service_tier(opts, %{"service_tier" => tier}, provider)
       when is_binary(tier) and tier != "" and provider in [:openai, :openai_codex, :azure],
       do: provider_option(opts, :service_tier, tier)

  defp service_tier(opts, %{"service_tier" => _tier}, _provider) do
    loss(:service_tier)
    opts
  end

  defp service_tier(opts, _ext, _provider), do: opts

  defp effort(opts, chat, model) do
    case client_effort(chat) do
      nil ->
        opts

      "default" ->
        Keyword.delete(opts, :reasoning_effort)

      value when value in @efforts ->
        values = effort_values(model)

        if is_nil(values) or value in values do
          Keyword.put(opts, :reasoning_effort, Reasoning.normalize_effort(value))
        else
          loss(:reasoning_effort)
          Keyword.delete(opts, :reasoning_effort)
        end

      _ ->
        loss(:reasoning_effort)
        Keyword.delete(opts, :reasoning_effort)
    end
  end

  defp client_effort(chat) do
    chat.ext["reasoning_effort"] || get_in(chat.ext, ["reasoning", "effort"]) ||
      get_in(chat.ext, ["output_config", "effort"]) || disabled_effort(chat.thinking)
  end

  defp disabled_effort(%{"type" => "disabled"}), do: "none"
  defp disabled_effort(_thinking), do: nil

  defp effort_values(model) do
    case declared_efforts(model) do
      nil when model.provider in [:openai, :openai_codex, :azure] ->
        case LLMDB.model(:openai, model.provider_model_id || model.id) do
          {:ok, catalogued} -> declared_efforts(catalogued)
          _ -> nil
        end

      values ->
        values
    end
  end

  defp declared_efforts(model) do
    case get_in(model.capabilities || %{}, [:reasoning, :effort]) do
      %{supported: false} ->
        []

      %{values: [_ | _] = values} ->
        values

      _ ->
        (model.extra || %{})
        |> Map.get("reasoning_options", [])
        |> List.wrap()
        |> Enum.find_value(fn
          %{"type" => "effort", "values" => [_ | _] = values} -> values
          _ -> nil
        end)
    end
  end

  defp format(opts, ext, provider) do
    format = ext["response_format"] || responses_format(get_in(ext, ["text", "format"]))

    cond do
      is_nil(format) ->
        opts

      provider in [:openai, :openai_codex, :azure, :ollama] ->
        provider_option(opts, :response_format, format_options(format))

      true ->
        loss(:response_format)
        opts
    end
  end

  defp responses_format(%{"type" => "json_schema"} = format),
    do: %{"type" => "json_schema", "json_schema" => Map.delete(format, "type")}

  defp responses_format(format), do: format

  defp format_options(%{"type" => "json_schema", "json_schema" => schema}),
    do: %{type: "json_schema", json_schema: schema}

  defp format_options(%{"type" => type}), do: %{type: type}
  defp format_options(format), do: format

  defp parallel(opts, %{"parallel_tool_calls" => value}, provider, stream?)
       when is_boolean(value) do
    if provider in [:openai, :openai_codex, :azure] do
      opts
      |> provider_option(:openai_parallel_tool_calls, value)
      |> preserve_parallel_false(value, provider, stream?)
    else
      loss(:parallel_tool_calls)
      opts
    end
  end

  defp parallel(opts, _ext, _provider, _stream?), do: opts

  # The pinned OpenAI/ Azure Chat encoder selects this boolean with `||`,
  # which drops false. Correct the prepared body at each transport boundary;
  # ReqLLM still owns preparation, decoding and cancellation.
  defp preserve_parallel_false(opts, false, provider, true) when provider in [:openai, :azure],
    do: Keyword.put(opts, :on_finch_request, &put_parallel_false/1)

  defp preserve_parallel_false(opts, false, provider, false) when provider in [:openai, :azure] do
    opts
    |> Keyword.update(:req_http_options, [adapter: &request/1], fn http ->
      Keyword.put(http, :adapter, &request/1)
    end)
  end

  defp preserve_parallel_false(opts, _value, _provider, _stream?), do: opts

  defp request(request), do: request |> put_parallel_false() |> Req.Finch.run()

  defp put_parallel_false(%{body: body} = request) do
    %{
      request
      | body:
          body
          |> IO.iodata_to_binary()
          |> Jason.decode!()
          |> Map.put("parallel_tool_calls", false)
          |> Jason.encode!()
    }
  end

  defp provider_option(opts, key, value),
    do: Keyword.update(opts, :provider_options, [{key, value}], &Keyword.put(&1, key, value))

  defp loss(kind),
    do: :telemetry.execute([:ixway, :egress, :translation_loss], %{count: 1}, %{dropped: kind})
end
