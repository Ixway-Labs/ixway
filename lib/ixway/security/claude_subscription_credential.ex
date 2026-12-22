defmodule Ixway.Security.ClaudeSubscriptionCredential do
  @moduledoc """
  Redaction for requests carrying Claude Code's native credential. The live
  connection contains only a marker. The owning process keeps an opaque
  replacement pattern until the request returns or raises.
  """

  alias Ixway.Security.Bearer
  alias Plug.Conn
  alias Plug.Conn.WrapperError

  @key :ixway_claude_subscription_redacted
  @scope {__MODULE__, :redaction_scope}
  @redacted "[REDACTED]"
  @native ~r/(?:\A|,)[ \t]*(?i:bearer)[ \t]+(sk-ant-oat[A-Za-z0-9_-]*)/
  @valid ~r/\A[ \t]*(?i:bearer)[ \t]+(sk-ant-oat[A-Za-z0-9_-]+)[ \t]*\z/

  @doc "Run the endpoint with redacted request data and hand the parsed credential to ingress."
  @spec protect(Conn.t(), (Conn.t(), map() | nil -> Conn.t())) :: Conn.t()
  def protect(%Conn{req_headers: headers} = conn, run) do
    if native_bearer?(headers) do
      values = Conn.get_req_header(conn, "authorization")
      secrets = values |> Enum.flat_map(&native_secrets/1) |> Enum.uniq()
      pattern = :binary.compile_pattern(secrets)
      callbacks = conn.private[:before_send] || []
      previous = Process.put(@scope, {pattern, callbacks})

      try do
        safe = protect_connection(conn, pattern, callbacks)
        guard(safe, fn -> run.(safe, single_credential(values)) end)
      after
        if previous, do: Process.put(@scope, previous), else: Process.delete(@scope)
      end
    else
      run.(conn, nil)
    end
  end

  @doc "Whether ingress replaced a native credential on this request."
  @spec protected?(Conn.t()) :: boolean()
  def protected?(%Conn{private: private}), do: is_map_key(private, @key)

  @doc "Replace native credential echoes in data about the current request."
  @spec redact(term()) :: term()
  def redact(data) do
    case Process.get(@scope) do
      {pattern, _} -> redact(data, pattern)
      nil -> data
    end
  end

  @doc "Sanitize an exception before Phoenix's router or endpoint sees it."
  @spec guard(Conn.t(), (-> result)) :: result when result: term()
  def guard(conn, run) do
    run.()
  rescue
    error in WrapperError -> raise_redacted(error.conn, error.kind, error.reason, error.stack)
  catch
    kind, reason -> raise_redacted(conn, kind, reason, __STACKTRACE__)
  end

  defp run_ingress_callbacks(%Conn{state: state} = conn)
       when state in [:set, :set_chunked, :set_file, :set_upgrade] do
    case Process.get(@scope) do
      {_pattern, callbacks} -> guard(conn, fn -> Enum.reduce(callbacks, conn, & &1.(&2)) end)
      nil -> conn
    end
  end

  defp run_ingress_callbacks(conn), do: conn

  defp protect_connection(conn, pattern, callbacks) do
    conn = %{
      conn
      | req_headers: redact_headers(conn.req_headers, pattern),
        request_path: redact_components(conn.request_path, "/", pattern, :path),
        query_string: redact_query(conn.query_string, pattern),
        path_info: Enum.map(conn.path_info, &redact_component(&1, pattern, :path)),
        path_params: redact(conn.path_params, pattern),
        query_params: redact(conn.query_params, pattern),
        params: redact(conn.params, pattern)
    }

    conn = Conn.put_private(conn, @key, true)

    # Pre-existing callbacks may enclose the bearer, and Phoenix gives the
    # entire private map to telemetry. Retain the callbacks off the conn.
    case callbacks do
      [] -> conn
      _ -> Conn.put_private(conn, :before_send, [&run_ingress_callbacks/1])
    end
  end

  @spec raise_redacted(Conn.t(), Exception.kind(), term(), Exception.stacktrace()) :: no_return()
  defp raise_redacted(conn, kind, reason, stack) do
    stack =
      Enum.map(stack, fn
        {module, function, args, location} when is_list(args) ->
          {module, function, length(args), redact(location)}

        frame ->
          redact(frame)
      end)

    WrapperError.reraise(%WrapperError{
      conn: conn,
      kind: kind,
      reason: redact(reason),
      stack: stack
    })
  end

  defp redact_query(query, pattern) do
    query
    |> String.split("&")
    |> Enum.map_join("&", fn pair ->
      pair
      |> String.split("=", parts: 2)
      |> Enum.map_join("=", &redact_component(&1, pattern, :query))
    end)
  end

  defp redact_components(value, separator, pattern, type) do
    value
    |> String.split(separator)
    |> Enum.map_join(separator, &redact_component(&1, pattern, type))
  end

  defp redact_component(value, pattern, type) do
    decoded = if type == :query, do: URI.decode_www_form(value), else: URI.decode(value)
    redacted = redact(decoded, pattern)

    cond do
      decoded == redacted -> value
      type == :query -> URI.encode_www_form(redacted)
      true -> URI.encode(redacted, &URI.char_unreserved?/1)
    end
  rescue
    ArgumentError -> redact(value, pattern)
  end

  defp native_bearer?([{"authorization", value} | rest]) do
    (:binary.match(value, "sk-ant-oat") != :nomatch and Regex.match?(@native, value)) or
      native_bearer?(rest)
  end

  defp native_bearer?([_ | rest]), do: native_bearer?(rest)
  defp native_bearer?([]), do: false

  defp native_secrets(value) do
    case Regex.scan(@native, value, capture: :all_but_first) do
      [] -> []
      tokens -> [value | List.flatten(tokens)]
    end
  end

  # Multiple Authorization fields are still ambiguous, even if just one is
  # native. Scrub the request but never select a credential from it.
  defp single_credential([value]) do
    case Regex.run(@valid, value, capture: :all_but_first) do
      [token] ->
        wire = if Bearer.token(value) == {:ok, token}, do: value, else: "Bearer " <> token
        %{original: value, wire: wire}

      nil ->
        nil
    end
  end

  defp single_credential(_values), do: nil

  defp redact_headers(headers, pattern) do
    # Generate the log correlation ID locally. Other client headers can
    # echo the native credential and must be scrubbed before either event.
    for {name, value} <- headers, name != "x-request-id" do
      if name == "authorization" do
        {name, @redacted}
      else
        {redact(name, pattern), redact(value, pattern)}
      end
    end
  end

  defp redact(value, pattern) when is_binary(value),
    do: :binary.replace(value, pattern, @redacted, [:global])

  defp redact(value, pattern) when is_list(value), do: Enum.map(value, &redact(&1, pattern))

  defp redact(%{} = value, pattern) do
    value
    |> Map.to_list()
    |> Map.new(fn {key, item} -> {redact(key, pattern), redact(item, pattern)} end)
  end

  defp redact(value, pattern) when is_tuple(value),
    do: value |> Tuple.to_list() |> redact(pattern) |> List.to_tuple()

  defp redact(value, _pattern), do: value
end
