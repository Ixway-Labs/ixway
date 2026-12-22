defmodule Ixway.Demo.Observed.Gate do
  @moduledoc """
  Private bounded ingress in front of the ordinary gateway.

  Authenticated token custody selects the lane and allowed job occurrences. Each
  accepted inference is durably reserved before forwarding. Native wire bytes
  and disclosure headers are preserved; this is not a provider adapter. Only
  discovery and OpenAI Chat inference are exposed. Failures keep reservations.
  """
  @behaviour Plug
  import Plug.Conn
  alias Ixway.Demo.Observed.{Budget, Journal}
  alias Ixway.Security.Bearer

  @doc "Binds the admission gate on loopback and returns its private URL."
  @spec start_link(keyword()) :: {:ok, pid(), String.t()}
  def start_link(opts) do
    uri = URI.parse(Keyword.fetch!(opts, :gateway))

    unless uri.scheme == "http" and uri.host == "127.0.0.1" and uri.path in [nil, ""],
      do: raise(ArgumentError, "gate requires a private literal-loopback gateway")

    {:ok, pid} = Bandit.start_link(plug: {__MODULE__, opts}, ip: {127, 0, 0, 1}, port: 0)
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    {:ok, pid, "http://127.0.0.1:#{port}"}
  end

  @impl true
  def init(opts), do: Map.new(opts)
  @impl true
  def call(conn, config) do
    token = token(conn)
    identity = config.tokens[token]

    cond do
      conn.method == "GET" and conn.request_path == "/.well-known/ixway" ->
        forward(conn, config, nil, nil)

      is_nil(identity) ->
        refuse(conn, 401, :unauthorized)

      conn.method == "GET" and conn.request_path == "/v1/models" ->
        forward(conn, config, nil, nil)

      conn.method == "POST" and conn.request_path == "/v1/chat/completions" ->
        inference(conn, config, identity)

      true ->
        refuse(conn, 403, :unsupported_path)
    end
  end

  defp inference(conn, config, identity) do
    limit = config.limits["request_bytes"]

    case read_body(conn, length: limit + 1, read_length: limit + 1, read_timeout: 5_000) do
      {:ok, bytes, advanced} when byte_size(bytes) <= limit ->
        with {:ok, body} <- Jason.decode(bytes),
             :ok <- body_allowed(body, config, identity),
             {:ok, occurrence} <- occurrence(advanced, identity),
             {:ok, id} <-
               Budget.reserve(
                 config.journal,
                 identity.lane,
                 occurrence,
                 byte_size(bytes),
                 context(advanced, config, occurrence)
               ) do
          forward(advanced, config, bytes, id)
        else
          {:error, reason} -> refuse(advanced, 429, reason)
        end

      {_, _, advanced} ->
        refuse(advanced, 413, :body_too_large)

      {:error, _} ->
        refuse(conn, 400, :body_read_failed)
    end
  end

  defp context(conn, config, occurrence) do
    session = List.first(get_req_header(conn, "x-ixway-session-id"))

    attempt =
      Journal.snapshot(config.journal)
      |> Map.get("attempts", %{})
      |> Map.values()
      |> Enum.find(
        &(&1["session_id"] == session and &1["job_id"] == occurrence and &1["status"] == "running")
      )

    %{"native_session_id" => session, "attempt_id" => if(attempt, do: attempt["id"])}
  end

  @doc "Closed billing/input surface: text messages, local function tools, one completion."
  @spec body_allowed(map(), map(), map()) :: :ok | {:error, atom()}
  def body_allowed(body, config, identity) when is_map(body) do
    with :ok <- billing_allowed(body, config, identity), do: content_allowed(body)
  end

  def body_allowed(_, _, _), do: {:error, :invalid_body}

  defp billing_allowed(body, config, identity) do
    cap = body["max_tokens"] || body["max_completion_tokens"]

    allowed =
      ~w(model messages tools tool_choice parallel_tool_calls stream stream_options prompt_cache_key temperature top_p max_tokens max_completion_tokens reasoning_effort response_format)

    cond do
      Map.keys(body) -- allowed != [] ->
        {:error, :unsupported_billing_fields}

      not session_cache_hint?(body) ->
        {:error, :unsupported_cache_key}

      Map.has_key?(body, "max_tokens") and Map.has_key?(body, "max_completion_tokens") ->
        {:error, :conflicting_output_limits}

      body["model"] != config.models[identity.lane] ->
        {:error, :model_not_allowed}

      not bounded_output?(cap, config.limits["output_tokens"]) ->
        {:error, :output_limit}

      true ->
        :ok
    end
  end

  # Lemieux sends this opaque session hash on OpenAI requests. The mock ignores
  # it. Keep cache retention and service tier outside the rehearsal protocol.
  defp session_cache_hint?(%{"prompt_cache_key" => key}) when is_binary(key),
    do: byte_size(key) == 40 and Regex.match?(~r/\Alemieux-[0-9a-f]{32}\z/, key)

  defp session_cache_hint?(body), do: not Map.has_key?(body, "prompt_cache_key")

  defp bounded_output?(cap, maximum), do: is_integer(cap) and cap > 0 and cap <= maximum

  defp content_allowed(body) do
    tools = body["tools"] || []

    cond do
      not is_list(body["messages"]) ->
        {:error, :messages_required}

      not Enum.all?(body["messages"], &text_message?/1) ->
        {:error, :text_only}

      not (is_list(tools) and Enum.all?(tools, &function_tool?/1)) ->
        {:error, :local_functions_only}

      true ->
        :ok
    end
  end

  defp text_message?(message) when is_map(message) do
    content = message["content"]
    calls = message["tool_calls"] || []

    Map.keys(message) -- ~w(role content tool_calls tool_call_id name) == [] and
      message["role"] in ~w(system developer user assistant tool) and
      is_list(calls) and Enum.all?(calls, &tool_call?/1) and
      text_content?(content, calls)
  end

  defp text_message?(_), do: false

  defp text_content?(content, _) when is_binary(content), do: true
  defp text_content?(nil, calls), do: calls != []
  defp text_content?(content, _) when is_list(content), do: Enum.all?(content, &text_part?/1)
  defp text_content?(_, _), do: false

  defp tool_call?(%{
         "type" => "function",
         "id" => id,
         "function" => %{"name" => name, "arguments" => args}
       }),
       do: is_binary(id) and is_binary(name) and is_binary(args)

  defp tool_call?(_), do: false

  defp text_part?(%{"type" => "text", "text" => text} = part),
    do: is_binary(text) and Map.keys(part) -- ~w(type text) == []

  defp text_part?(_), do: false

  defp function_tool?(%{
         "type" => "function",
         "function" => %{"name" => name, "parameters" => params}
       }),
       do: is_binary(name) and is_map(params)

  defp function_tool?(_), do: false

  defp occurrence(_conn, %{lane: "analysis"}), do: {:ok, "analysis"}

  defp occurrence(conn, identity) do
    value = List.first(get_req_header(conn, "x-ixway-workflow"))
    if value in identity.jobs, do: {:ok, value}, else: {:error, :wrong_actor_job}
  end

  # API bytes are relayed with nosniff and only JSON/SSE MIME types; every other
  # upstream type is served as opaque octet-stream, never browser-interpreted HTML.
  # sobelow_skip ["XSS.SendResp"]
  defp forward(conn, config, body, reservation) do
    headers =
      Enum.reject(conn.req_headers, fn {name, _} ->
        name in ~w(host content-length connection accept-encoding)
      end)

    result =
      Req.request(
        method: conn.method,
        url: config.gateway <> conn.request_path,
        headers: headers,
        body: body,
        retry: false,
        redirect: false,
        decode_body: false,
        receive_timeout: 120_000,
        connect_options: [timeout: 2_000],
        into: &bounded_response/2
      )

    case result do
      {:ok, response} ->
        settle_response(config.journal, reservation, response)

        conn =
          conn
          |> put_resp_content_type("application/octet-stream")
          |> put_resp_header("x-content-type-options", "nosniff")

        conn = Enum.reduce(response.headers, conn, &disclosure_header/2)

        send_resp(conn, response.status, response.body || "")

      {:error, _} ->
        refuse(conn, 502, :ambiguous_upstream_request)
    end
  end

  defp bounded_response({:data, data}, {request, response}) do
    previous = response.body || ""

    if byte_size(previous) + byte_size(data) <= 1_048_576,
      do: {:cont, {request, %{response | body: previous <> data}}},
      else: {:halt, {request, %{response | body: previous, status: 502}}}
  end

  defp settle_response(_journal, nil, _response), do: :ok
  defp settle_response(_journal, _id, %{status: 502}), do: :ok

  defp settle_response(journal, reservation, response) do
    id = response.headers |> Map.get("x-ixway-request-id", []) |> List.first()

    Budget.settle(journal, reservation, %{
      "gateway_request_id" => id,
      "http_status" => response.status
    })
  end

  defp disclosure_header({"content-type", [value | _]}, conn) do
    mime = value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()

    if mime in ["application/json", "text/event-stream"],
      do: put_resp_header(conn, "content-type", value),
      else: conn
  end

  defp disclosure_header({name, values}, conn) do
    if String.starts_with?(name, "x-ixway-"),
      do: put_resp_header(conn, name, Enum.join(values, ", ")),
      else: conn
  end

  defp token(conn) do
    List.first(get_req_header(conn, "x-ixway-key")) ||
      case conn |> get_req_header("authorization") |> List.first() |> Bearer.token() do
        {:ok, value} -> value
        :error -> nil
      end
  end

  defp refuse(conn, status, reason),
    do:
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(%{error: inspect(reason)}))
      |> halt()
end
