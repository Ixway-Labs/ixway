defmodule Ixway.AskStubBackend do
  @moduledoc "Ask scenario builders using Lemieux's native Scripted provider."
  alias Lemieux.Providers.Scripted

  def provider(script), do: Scripted.new(Enum.map(script, &turn/1))

  defp turn({:text, chunks}), do: turn({:text, chunks, []})

  defp turn({:text, chunks, opts}),
    do: Scripted.complete(Enum.join(chunks), fragments: chunks, usage: usage(opts))

  defp turn({:tool_call, name, args}), do: turn({:tool_call, name, args, []})

  defp turn({:tool_call, name, args, opts}) do
    text(opts) ++ Scripted.tool_call(Ecto.UUID.generate(), name, args, usage: usage(opts))
  end

  defp turn({:tool_calls, calls}), do: turn({:tool_calls, calls, []})

  defp turn({:tool_calls, calls, opts}) do
    text(opts) ++
      Scripted.tool_calls(
        Enum.map(calls, fn {name, args} ->
          %{id: Ecto.UUID.generate(), name: name, arguments: args}
        end),
        usage: usage(opts)
      )
  end

  defp turn({:stop, reason, chunks}), do: turn({:stop, reason, chunks, []})

  defp turn({:stop, reason, chunks, opts}),
    do: Scripted.complete(Enum.join(chunks), usage: usage(opts), finish_reason: reason(reason))

  defp turn({:delayed, delay_ms, response}),
    do: Scripted.delayed(delay_ms, turn(response))

  defp turn({:error, reason}), do: Scripted.error(reason)

  # A turn that depends on what the loop actually sent — a result_id the
  # query surface minted, say — built from the request when it arrives.
  defp turn(fun) when is_function(fun, 1), do: fn request -> turn(fun.(request)) end
  defp text(opts), do: if(opts[:text], do: [{:text_delta, opts[:text]}], else: [])
  defp usage(opts), do: Keyword.get(opts, :usage, %{"input_tokens" => 100, "output_tokens" => 50})
  defp reason("max_tokens"), do: :length
  defp reason("end_turn"), do: :stop
  defp reason("refusal"), do: :refusal
end
