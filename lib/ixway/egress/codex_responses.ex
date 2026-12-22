defmodule Ixway.Egress.CodexResponses do
  @moduledoc """
  Native Responses relay for Codex targets (ADR-0222).

  ReqLLM owns endpoint and credential preparation, but a Responses client
  already speaks the upstream protocol. Its custom tools, namespaces, literal
  programs, encrypted reasoning and output events must survive without a
  function-tool projection. The existing Finch relay owns backpressure,
  cancellation, keepalives, drain and pre-content failover.

  Chat clients continue through ReqLLM translation. Buffered Responses collect
  the native stream's terminal response without projecting its output items.
  This is a protocol compatibility path, not a WebSocket adapter.
  """

  alias Ixway.Egress.{NativeResponses, Request}
  alias ReqLLM.Providers.OpenAICodex
  alias ReqLLM.Providers.OpenAICodex.ResponsesLite

  @doc "Prepares a Codex request while retaining native Responses controls and continuation state."
  @spec execute(
          request :: Request.t(),
          conn :: Plug.Conn.t(),
          model :: LLMDB.Model.t(),
          opts :: keyword()
        ) ::
          {:ok, Plug.Conn.t(), Ixway.Egress.Result.t()}
          | {:upstream_error, Plug.Conn.t(), Ixway.Egress.Result.t()}
          | {:error, Plug.Conn.t(), term()}
  def execute(request, conn, model, opts) do
    case OpenAICodex.attach_stream(model, ReqLLM.Context.new([]), opts, Ixway.Finch) do
      {:ok, prepared} ->
        body =
          request.body |> IO.iodata_to_binary() |> Jason.decode!() |> native_body(model, opts)

        NativeResponses.relay(request, conn, prepared, body)

      {:error, reason} ->
        {:error, conn, reason}
    end
  end

  defp native_body(body, model, opts) do
    body =
      body
      |> Map.drop(["max_output_tokens", "max_completion_tokens"])
      |> Map.put("model", model.provider_model_id || model.id)
      |> Map.put("store", false)
      |> Map.put("stream", true)
      |> Map.update!("input", &native_input/1)
      |> Map.put_new("include", ["reasoning.encrypted_content"])
      |> put_cache_key(opts)

    # Already-lite clients carry their tools and instructions inside input.
    # Applying the conversion twice inserts a second tool preamble.
    if Enum.any?(List.wrap(body["input"]), &match?(%{"type" => "additional_tools"}, &1)) do
      body
    else
      body |> Map.put_new("instructions", "") |> ResponsesLite.apply_body(model)
    end
  end

  defp native_input(input) when is_binary(input),
    do: [
      %{
        "type" => "message",
        "role" => "user",
        "content" => [%{"type" => "input_text", "text" => input}]
      }
    ]

  defp native_input(input), do: input

  defp put_cache_key(body, opts) do
    case get_in(opts, [:provider_options, :prompt_cache_key]) do
      key when is_binary(key) -> Map.put_new(body, "prompt_cache_key", key)
      _ -> body
    end
  end
end
