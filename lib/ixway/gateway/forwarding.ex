defmodule Ixway.Gateway.Forwarding do
  @moduledoc """
  A backend's control over the client headers and query parameters relayed
  upstream with its credential.

  By default the gateway forwards a client's headers (less hop-by-hop,
  credential, proxy and `x-ixway-*` ones) and its query string unchanged, so
  a client may send `openai-organization`, `openai-project`, `cf-aig-*` or a
  query parameter and have it reach the provider under the operator's key.
  That stays the default. A backend may declare:

      forwarding: %{
        # The operator's value wins: a client's header of that name is dropped.
        pin_headers: %{"openai-organization" => "org-operator"},
        # Never relayed. A trailing `*` matches a prefix.
        deny_headers: ["openai-project", "cf-aig-*"],
        # Never relayed. `"*"` drops the whole query string.
        deny_query: ["*"]
      }

  The topology document takes the same object as `"forwarding"`.
  `normalize!/4` checks it when the backend is built, so a bad declaration
  is refused at config load, never at request time.

  The normal form also carries the backend's `trace_context` (`:strip`, the
  default, or `:preserve`), which is declared beside it as before: whether
  the client's W3C trace headers are relayed is the same kind of decision.

  ## Hosted defaults

  On a managed (hosted multi-tenant) installation a backend that uses the
  operator's credential and declares no `forwarding` gets `hosted_defaults/0`:
  `openai-organization`, `openai-project`, `cf-aig-*` and the query string
  are denied, because there one operator credential serves many tenants.
  A `:client_passthrough` backend forwards the client's own credential, so
  its organization headers stay the client's. A self-hosted installation
  keeps today's forwarding unless a backend declares otherwise.
  """

  @typedoc "A normalized declaration: trace context, pinned `{name, value}` pairs and denials."
  @type t :: %{
          trace_context: :strip | :preserve,
          pin_headers: [{String.t(), String.t()}],
          deny_headers: [String.t()],
          deny_query: :all | [String.t()]
        }

  # `trace_context` is accepted inside the object too, so a backend rebuilt
  # from its own struct normalizes to the same value.
  @fields ~w(trace_context pin_headers deny_headers deny_query)a
  @token ~r/\A[a-z0-9!#$%&'*+.^_`|~-]+\z/
  @max_value 1024
  # Headers the gateway itself owns: credentials (backend auth decides),
  # framing and hop-by-hop headers, and its own control headers. A pin of one
  # would fight the gateway, so it is refused.
  @gateway_owned ~w(authorization x-api-key x-goog-api-key api-key xi-api-key host content-length
                    accept-encoding connection keep-alive te trailer transfer-encoding upgrade
                    proxy-authorization cookie set-cookie)

  @default %{trace_context: :strip, pin_headers: [], deny_headers: [], deny_query: []}

  @hosted %{
    @default
    | deny_headers: ["openai-organization", "openai-project", "cf-aig-*"],
      deny_query: :all
  }

  @doc "Today's forwarding: trace context stripped, every other client header and the query relayed."
  @spec default() :: t()
  def default, do: @default

  @doc "What a managed installation denies on an operator-credential backend."
  @spec hosted_defaults() :: t()
  def hosted_defaults, do: @hosted

  @doc """
  Normalizes a backend's declaration with its `trace_context`. With nothing
  declared it is `default/0`, or on a managed installation (`managed?`)
  `hosted_defaults/0` unless the backend forwards the client's own credential
  (`auth: :client_passthrough`). Raises `ArgumentError` naming the backend
  for anything it cannot honour.
  """
  @spec normalize!(
          declared :: map() | keyword() | nil,
          trace_context :: term(),
          backend :: %{:id => String.t(), :auth => term(), optional(term()) => term()},
          managed? :: boolean()
        ) :: t()
  def normalize!(declared, trace_context, backend, managed?) do
    base = base!(declared, backend, managed?)

    case trace_context do
      nil -> base
      mode -> %{base | trace_context: trace!(mode, backend)}
    end
  end

  defp base!(nil, %{auth: :client_passthrough}, _managed?), do: @default
  defp base!(nil, _backend, true), do: @hosted
  defp base!(nil, _backend, false), do: @default

  defp base!(declared, backend, _managed?) when is_list(declared) or is_map(declared) do
    declared = Map.new(declared, fn {key, value} -> {field!(key, backend), value} end)

    normalized = %{
      trace_context: trace!(Map.get(declared, :trace_context, :strip), backend),
      pin_headers: pins!(Map.get(declared, :pin_headers, %{}), backend),
      deny_headers: patterns!(Map.get(declared, :deny_headers, []), backend),
      deny_query: query!(Map.get(declared, :deny_query, []), backend)
    }

    case Enum.filter(normalized.pin_headers, fn {name, _} ->
           denied?(name, normalized.deny_headers)
         end) do
      [] -> normalized
      [{name, _} | _] -> raise!(backend, "#{name} is both pinned and denied")
    end
  end

  defp base!(other, backend, _managed?),
    do: raise!(backend, "must be an object, got #{inspect(other)}")

  defp trace!(mode, _backend) when mode in [:strip, :preserve], do: mode

  defp trace!(mode, backend) do
    raise ArgumentError,
          "backend #{backend.id}: trace_context must be :strip or :preserve, got " <>
            inspect(mode)
  end

  @doc "The backend's trace-context mode."
  @spec trace_context(forwarding :: t()) :: :strip | :preserve
  def trace_context(%{trace_context: mode}), do: mode

  @doc """
  The headers relayed upstream: the gateway's filtered client headers less
  the denied and pinned names, then the pins. With neither, unchanged.
  """
  @spec headers(headers :: [{String.t(), String.t()}], forwarding :: t()) ::
          [{String.t(), String.t()}]
  def headers(headers, %{pin_headers: [], deny_headers: []}), do: headers

  def headers(headers, %{pin_headers: pins, deny_headers: deny}) do
    pinned = Enum.map(pins, &elem(&1, 0))

    Enum.reject(headers, fn {name, _value} -> name in pinned or denied?(name, deny) end) ++ pins
  end

  @doc """
  The query string relayed upstream. Kept parameters keep their original
  bytes and order; only whole parameters are dropped.
  """
  @spec query(query_string :: String.t(), forwarding :: t()) :: String.t()
  def query(_query_string, %{deny_query: :all}), do: ""
  def query(query_string, %{deny_query: []}), do: query_string

  def query(query_string, %{deny_query: denied}) do
    query_string
    |> String.split("&")
    |> Enum.reject(&(param_name(&1) in denied))
    |> Enum.join("&")
  end

  defp param_name(segment),
    do: segment |> String.split("=", parts: 2) |> hd() |> URI.decode_www_form()

  defp denied?(name, patterns), do: Enum.any?(patterns, &matches?(name, &1))

  defp matches?(name, pattern) do
    if String.ends_with?(pattern, "*"),
      do: String.starts_with?(name, String.trim_trailing(pattern, "*")),
      else: name == pattern
  end

  defp field!(key, backend) when is_binary(key) do
    case Enum.find(@fields, &(Atom.to_string(&1) == key)) do
      nil -> raise!(backend, "unknown field #{inspect(key)}; expected #{inspect(@fields)}")
      field -> field
    end
  end

  defp field!(key, _backend) when key in @fields, do: key
  defp field!(key, backend), do: raise!(backend, "unknown field #{inspect(key)}")

  defp pins!(pins, backend) when is_map(pins) or is_list(pins) do
    pins
    |> Enum.map(fn
      {name, value} -> {header_name!(name, backend, :pin), pin_value!(name, value, backend)}
      other -> raise!(backend, "pin_headers entries are name => value, got #{inspect(other)}")
    end)
    |> Enum.sort()
    |> unique!(backend)
  end

  defp pins!(other, backend),
    do: raise!(backend, "pin_headers must be an object of name => value, got #{inspect(other)}")

  defp patterns!(patterns, backend) when is_list(patterns),
    do: Enum.map(patterns, &header_name!(&1, backend, :deny))

  defp patterns!(other, backend),
    do: raise!(backend, "deny_headers must be a list of names, got #{inspect(other)}")

  # Idempotent: a backend rebuilt from its own struct passes the normal form.
  defp query!(:all, _backend), do: :all
  defp query!(["*"], _backend), do: :all
  defp query!("*", _backend), do: :all

  defp query!(names, backend) when is_list(names) do
    Enum.map(names, fn
      "*" ->
        raise!(backend, ~s(deny_query takes "*" alone or parameter names))

      name when is_binary(name) and name != "" ->
        name

      other ->
        raise!(backend, "deny_query entries are parameter names, got #{inspect(other)}")
    end)
  end

  defp query!(other, backend),
    do: raise!(backend, ~s(deny_query must be "*" or a list of names, got #{inspect(other)}))

  defp header_name!(name, backend, kind) when is_atom(name) and not is_nil(name),
    do: header_name!(Atom.to_string(name), backend, kind)

  defp header_name!(name, backend, kind) when is_binary(name) do
    lower = String.downcase(name)
    bare = if kind == :deny, do: String.trim_trailing(lower, "*"), else: lower

    cond do
      not Regex.match?(@token, bare) or String.contains?(bare, "*") ->
        raise!(backend, "#{inspect(name)} is not a header name")

      kind == :pin and (lower in @gateway_owned or String.starts_with?(lower, "x-ixway-")) ->
        raise!(backend, "#{lower} is set by the gateway and cannot be pinned")

      true ->
        lower
    end
  end

  defp header_name!(name, backend, _kind),
    do: raise!(backend, "#{inspect(name)} is not a header name")

  defp pin_value!(name, value, backend) when is_binary(value) do
    if byte_size(value) <= @max_value and not String.contains?(value, ["\r", "\n", <<0>>]),
      do: value,
      else: raise!(backend, "the pinned value of #{name} must be one line of at most 1 KB")
  end

  defp pin_value!(name, _value, backend),
    do: raise!(backend, "the pinned value of #{name} must be a string")

  defp unique!(pins, backend) do
    case pins |> Enum.map(&elem(&1, 0)) |> Enum.frequencies() |> Enum.find(&(elem(&1, 1) > 1)) do
      nil -> pins
      {name, _} -> raise!(backend, "#{name} is pinned twice")
    end
  end

  defp raise!(backend, message),
    do: raise(ArgumentError, "backend #{backend.id}: forwarding: #{message}")
end
