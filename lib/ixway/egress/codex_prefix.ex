defmodule Ixway.Egress.CodexPrefix do
  @moduledoc """
  Keeps a Chat client's leading instruction-message boundaries on Codex.

  The generic Codex encoder joins every system/developer message into one
  instruction string, dropping content boundaries and explicit breakpoints.
  Restore the leading messages after preparation,
  retaining their order and content without changing request identity or the
  session cache key. Unsupported/interleaved instruction shapes stay on the
  generic projection and emit a translation loss.
  """

  alias Ixway.Egress.Request

  @doc "Preserves the leading instruction messages when preparing a Chat request for Codex."
  @spec options(keyword(), Request.t(), atom()) :: keyword()
  def options(
        opts,
        %Request{
          ingress_dialect: :openai_chat,
          parsed_body: %{"messages" => messages},
          stream: stream?
        },
        :openai_codex
      ) do
    {prefix, rest} = Enum.split_while(messages, &instruction?/1)

    cond do
      Enum.any?(rest, &instruction?/1) ->
        loss()
        opts

      length(prefix) > 1 or Enum.any?(prefix, &marked?/1) ->
        case instruction_items(prefix) do
          {:ok, items, joined} ->
            install(opts, stream?, items, joined)

          :unsupported ->
            loss()
            opts
        end

      true ->
        opts
    end
  end

  def options(opts, _request, _provider), do: opts

  defp instruction?(%{"role" => role}), do: role in ["system", "developer"]
  defp instruction?(_message), do: false

  defp marked?(%{"content" => parts}) when is_list(parts),
    do: Enum.any?(parts, &(is_map(&1) and Map.has_key?(&1, "prompt_cache_breakpoint")))

  defp marked?(_message), do: false

  defp instruction_items(prefix) do
    parts = Enum.map(prefix, &content_parts(&1["content"]))

    if Enum.any?(parts, &is_nil/1) do
      :unsupported
    else
      items = Enum.map(parts, &%{"role" => "developer", "content" => &1})
      texts = Enum.map(parts, fn blocks -> Enum.map_join(blocks, & &1["text"]) end)

      {:ok, items, Enum.join(texts, "\n\n")}
    end
  end

  defp content_parts(text) when is_binary(text), do: [%{"type" => "input_text", "text" => text}]

  defp content_parts(parts) when is_list(parts) do
    if Enum.all?(parts, &match?(%{"type" => "text", "text" => text} when is_binary(text), &1)),
      do:
        Enum.map(
          parts,
          &(&1 |> Map.take(["text", "prompt_cache_breakpoint"]) |> Map.put("type", "input_text"))
        ),
      else: nil
  end

  defp content_parts(_), do: nil

  defp install(opts, true, items, joined) do
    previous = Keyword.get(opts, :on_finch_request, &Function.identity/1)

    Keyword.put(opts, :on_finch_request, fn request ->
      request |> previous.() |> rewrite(items, joined)
    end)
  end

  defp install(opts, false, items, joined) do
    adapter = fn request -> request |> rewrite(items, joined) |> Req.Finch.run() end

    Keyword.update(
      opts,
      :req_http_options,
      [adapter: adapter],
      &Keyword.put(&1, :adapter, adapter)
    )
  end

  defp rewrite(%{body: raw} = request, items, joined) do
    body = raw |> IO.iodata_to_binary() |> Jason.decode!()
    body = restore(body, items, joined)
    %{request | body: Jason.encode!(body)}
  end

  defp restore(%{"instructions" => joined, "input" => input} = body, items, joined),
    do: %{body | "instructions" => "", "input" => items ++ input}

  defp restore(
         %{
           "input" => [
             %{"type" => "additional_tools"} = tools,
             %{"role" => "developer", "content" => [%{"type" => "input_text", "text" => joined}]}
             | rest
           ]
         } = body,
         items,
         joined
       ),
       do: %{body | "input" => [tools | items] ++ rest}

  defp restore(body, _items, _joined) do
    loss()
    body
  end

  defp loss,
    do:
      :telemetry.execute([:ixway, :egress, :translation_loss], %{count: 1}, %{
        dropped: :instruction_boundaries
      })
end
