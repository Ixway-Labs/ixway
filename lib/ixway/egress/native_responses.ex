defmodule Ixway.Egress.NativeResponses do
  @moduledoc """
  Preserves native Responses state when the selected transport speaks Responses.

  ReqLLM prepares the endpoint and authentication. Ixway relays the protected
  body and native output, preserving opaque reasoning, assistant phase, custom
  tool programs and extension items across turns. This path is selected only
  after ReqLLM resolves the model to the Responses surface.
  """

  alias Ixway.Egress.{BufferedResponses, Passthrough, Request, Result}
  alias ReqLLM.Providers.OpenAI

  @doc "Prepares provider authentication and relays the native Responses request without projecting it through Chat."
  @spec execute(Request.t(), Plug.Conn.t(), LLMDB.Model.t(), keyword()) ::
          {:ok, Plug.Conn.t(), Result.t()}
          | {:upstream_error, Plug.Conn.t(), Result.t()}
          | {:error, Plug.Conn.t(), term()}
  def execute(request, conn, model, opts) do
    case OpenAI.attach_stream(model, ReqLLM.Context.new([]), opts, Ixway.Finch) do
      {:ok, prepared} ->
        body =
          request.body
          |> IO.iodata_to_binary()
          |> Jason.decode!()
          |> Map.put("model", model.provider_model_id || model.id)
          |> Map.put("stream", true)

        relay(request, conn, prepared, body)

      {:error, reason} ->
        {:error, conn, reason}
    end
  end

  @doc false
  @spec relay(Request.t(), Plug.Conn.t(), Finch.Request.t(), map()) ::
          {:ok, Plug.Conn.t(), Result.t()}
          | {:upstream_error, Plug.Conn.t(), Result.t()}
          | {:error, Plug.Conn.t(), term()}
  def relay(request, conn, prepared, body) do
    headers =
      request.headers |> Map.new() |> Map.merge(Map.new(prepared.headers)) |> Map.to_list()

    url =
      URI.to_string(%URI{
        scheme: to_string(prepared.scheme),
        host: prepared.host,
        port: prepared.port,
        path: prepared.path,
        query: prepared.query
      })

    native = %{request | url: url, headers: headers, body: Jason.encode!(body)}

    if request.stream,
      do: Passthrough.execute(native, conn),
      else: BufferedResponses.execute(native, conn)
  end
end
