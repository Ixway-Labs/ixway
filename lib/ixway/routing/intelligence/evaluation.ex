defmodule Ixway.Routing.Intelligence.Evaluation do
  @moduledoc """
  ReqLLM's TypeSafe protocol with Ixway's transport policy for System One profiles.
  Compatible endpoints share the wire protocol. Workers AI wraps it in its REST envelope.
  """

  alias Ixway.EgressGuard
  alias ReqLLM.Error.API.Request, as: RequestError

  @path "/v1/systemone"
  @max_response_bytes 262_144
  @unauthenticated "ixway-unauthenticated"

  @doc "Sends the typed evaluation using the configured endpoint protocol and timeout."
  @spec run(profile :: map(), credential :: String.t() | nil, state :: term(), questions :: map()) ::
          {:ok, ReqLLM.Response.t()} | {:error, term()}
  def run(profile, credential, state, questions) do
    timeout = profile["timeout_ms"]

    with {:ok, path} <- path(profile, questions) do
      ReqLLM.evaluate(model(profile), state, questions,
        api_key: credential || @unauthenticated,
        base_url: profile["base_url"],
        evaluate_path: path,
        answer_validation: :strict,
        max_retries: 0,
        receive_timeout: timeout,
        # Use synchronous Finch checkout so Pump and the judge supervisors can
        # stop the transport with their owning process.
        total_timeout: :infinity,
        req_http_options: [
          adapter: &request(&1, profile, credential),
          redirect: false,
          compressed: false,
          decode_body: false,
          into: &collect/2,
          request_timeout: timeout,
          finch: finch(profile, timeout)
        ]
      )
    end
  end

  defp model(%{"model" => id}) do
    %{
      provider: :typesafe,
      id: id,
      capabilities: %{evaluate: true},
      execution: %{
        evaluate: %{
          supported: true,
          family: "typesafe_systemone",
          wire_protocol: "typesafe_systemone",
          path: @path,
          provider_model_id: id
        }
      }
    }
  end

  defp path(%{"provider" => "cloudflare", "model" => id}, questions)
       when id in ~w(clef clef-flash) and map_size(questions) in 1..64,
       do: {:ok, "/run/@cf/cloudflare/" <> id}

  defp path(%{"provider" => provider}, _) when provider in ~w(endpoint typesafe), do: {:ok, @path}
  defp path(_, _), do: {:error, :invalid_request}

  defp finch(%{"provider" => "endpoint"}, timeout),
    do: [
      pool_timeout: timeout,
      conn_opts: EgressGuard.connect_options(transport_opts: [timeout: timeout])
    ]

  defp finch(_profile, timeout),
    do: [pool_timeout: timeout, conn_opts: [transport_opts: [timeout: timeout]]]

  defp request(request, profile, credential) do
    request =
      if credential, do: request, else: Req.Request.delete_header(request, "authorization")

    request = preserve_payload(request, profile)

    if IO.iodata_length(request.body) <= profile["max_request_bytes"] do
      request |> Req.Finch.run() |> decode(profile["provider"])
    else
      {request,
       RequestError.exception(
         reason: "Evaluation request exceeds byte budget",
         provider_code: "request_too_large"
       )}
    end
  end

  defp preserve_payload(request, profile) do
    # TypeSafe uses ReqLLM's schema ordering pass, which can also encounter
    # arbitrary JSON inside evaluation evidence. Keep the original rubric and state.
    json =
      Map.merge(request.options.json, %{
        model: profile["model"],
        questions: request.options.questions,
        state: request.options.state
      })

    json =
      if profile["return_meta"],
        do: Map.put(json, :options, %{return_meta: true}),
        else: json

    if json == request.options.json,
      do: request,
      else: %{request | body: Jason.encode_to_iodata!(json)}
  end

  defp collect({:data, bytes}, {request, response}) do
    size = Map.get(response.private, :received_bytes, 0) + byte_size(bytes)

    if size > @max_response_bytes do
      {:halt, {request, Req.Response.put_private(response, :oversized, true)}}
    else
      response =
        response
        |> Req.Response.put_private(:received_bytes, size)
        |> Map.put(:body, [response.body, bytes])

      {:cont, {request, response}}
    end
  end

  defp decode({request, %Req.Response{private: %{oversized: true}}}, _provider),
    do:
      {request,
       RequestError.exception(
         reason: "Evaluation response exceeds byte budget",
         provider_code: "response_too_large"
       )}

  defp decode({request, %Req.Response{} = response}, provider) do
    body = response.body |> IO.iodata_to_binary() |> Jason.decode()

    case {response.status, body} do
      {200, {:ok, body}} when is_map(body) ->
        {request, %{response | body: unwrap(body, response, provider)}}

      {200, _} ->
        {request, %{response | body: nil}}

      {status, _} ->
        error_body =
          case body do
            {:ok, value} when is_map(value) -> value
            _ -> nil
          end

        {request,
         RequestError.exception(
           reason: "Evaluation refused",
           status: status,
           response_body: error_body
         )}
    end
  end

  defp decode(result, _provider), do: result

  defp unwrap(%{"success" => true, "errors" => [], "result" => result}, response, "cloudflare")
       when is_map(result),
       do: put_request_id(result, response, "cf-ray")

  defp unwrap(_body, _response, "cloudflare"), do: nil
  defp unwrap(body, response, _provider), do: put_request_id(body, response, "x-request-id")

  defp put_request_id(body, response, header),
    do: Map.put(body, :ixway_request_id, List.first(Req.Response.get_header(response, header)))
end
