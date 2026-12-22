defmodule Ixway.Security.BodyCredentials do
  @moduledoc """
  Credentials a request carries in its body, at fields each dialect declares.

  Header redaction (`Ixway.Security.Credentials`) never sees these, and the
  block walk does not read the sections they live in, so before this module
  the raw capture kept them verbatim. Two APIs put a credential for a *third*
  party in the request body:

    * Anthropic Messages: `mcp_servers[].authorization_token`, the bearer
      token for a remote MCP server, beside its `url`.
    * OpenAI Responses: a `tools[]` entry of type `mcp` (servers and
      connectors alike) with `authorization` and `headers`, beside its
      `server_url`.

  A declared field is replaced only in what Ixway **stores**. The gateway has
  already forwarded the client's bytes by the time settlement runs, and
  nothing here is reachable from the request path.

  ## The marker

  A secret becomes `[REDACTED:fp:<fingerprint>]`, the fingerprint being
  `Ixway.Observe.credential_fingerprint/1` — the namespace the capture's
  header scrubbing and `upstream_credential_fp` already use. A reader can see
  that a credential was present and an operator can tell which of their
  tokens it was, which is what rotation after a disclosure needs. It is the
  same unkeyed 48-bit prefix the headers carry, so it confirms a guessed
  low-entropy token exactly as theirs does; it does not reveal one.

  A URL keeps its scheme, host and path; only its userinfo and the values of
  credential-named query parameters are replaced.

  ## Bytes, not a re-encoding

  Each found value is replaced where its whole JSON string occurs, in the
  stored bytes, so the capture stays byte-faithful everywhere else and a
  stored body is still the client's serialization. Only when a client escaped
  a value in a way the encoder would not (so the bytes cannot be found) is the
  body decoded, rewritten and re-encoded — a capture that loses its exact
  serialization rather than one that keeps the credential.

  Replacement is deterministic in the request alone: it does not consult
  capture policy, so the same request yields the same stored bytes and the
  same block identities whether or not its capture is retained.
  """

  alias Ixway.JSON.Object
  alias Ixway.Security.Credentials

  @typedoc "A whole JSON string found at a declared field, and what it is stored as."
  @type replacement :: {original :: String.t(), stored :: String.t()}

  # Per dialect: a path to each credential-bearing field and how its value is
  # redacted. Path steps are a map key, `:each` (every list element),
  # `{:where, key, value}` (only a map whose `key` equals `value`) or
  # `:values` (every value of a map, with its key as the name).
  @fields %{
    anthropic: [
      {["mcp_servers", :each, "authorization_token"], :secret},
      {["mcp_servers", :each, "url"], :url}
    ],
    responses: [
      {["tools", :each, {:where, "type", "mcp"}, "authorization"], :secret},
      {["tools", :each, {:where, "type", "mcp"}, "headers", :values], :header},
      {["tools", :each, {:where, "type", "mcp"}, "server_url"], :url}
    ]
  }

  # Header values sent to an MCP server under a name like these are
  # credentials, alongside every name `Credentials` already treats as one.
  @credential_name ~r/(?i)auth|token|key|secret|session|cookie|password|signature|credential/

  @doc "The declared credential-bearing fields, by ingress dialect."
  @spec fields() :: %{atom() => [{list(), :secret | :header | :url}]}
  def fields, do: @fields

  @doc """
  True when a header an MCP declaration sends under `name` carries a
  credential: the rule `find/2` redacts by. Reads the name only.
  """
  @spec credential_header?(name :: term()) :: boolean()
  def credential_header?(name) when is_binary(name),
    do: Credentials.sensitive_header?(name) or Regex.match?(@credential_name, name)

  def credential_header?(_name), do: false

  @doc """
  The credentials a decoded request states at its dialect's declared fields,
  as `{original, stored}` pairs. Empty for any dialect without declarations.
  """
  @spec find(dialect :: atom(), decoded :: map() | nil) :: [replacement()]
  def find(dialect, %{} = decoded) do
    @fields
    |> Map.get(dialect, [])
    |> Enum.flat_map(fn {path, kind} -> collect(decoded, path, nil, kind) end)
    |> Enum.flat_map(&replacement/1)
    |> Enum.uniq()
  end

  def find(_dialect, _decoded), do: []

  @doc """
  Redacts an already stored request and response by the request's declared
  fields: for a reader of captures written before settlement redacted them.

  `dialect` may be the stored `ingress_dialect` label; an unknown one has no
  declarations and changes nothing.
  """
  @spec protect(dialect :: atom() | String.t() | nil, request :: binary() | nil, response) ::
          {binary() | nil, response}
        when response: binary() | nil
  def protect(dialect, request, response) when is_binary(request) do
    with {:ok, decoded} <- Object.decode(request),
         [_ | _] = found <- find(dialect_atom(dialect), decoded) do
      {redact(request, found), redact(response, found)}
    else
      _nothing -> {request, response}
    end
  end

  def protect(_dialect, request, response), do: {request, response}

  defp dialect_atom(dialect) when is_atom(dialect), do: dialect

  defp dialect_atom(label) when is_binary(label),
    do: Enum.find(Map.keys(@fields), &(Atom.to_string(&1) == label))

  @doc "The secret values among `replacements`, for exact redaction of error text."
  @spec secrets(replacements :: [replacement()]) :: [String.t()]
  def secrets(replacements), do: for({original, _stored} <- replacements, do: original)

  @doc """
  Replaces each found value wherever its whole JSON string occurs in `body`.

  `nil` stays `nil`. A body with no replacements is returned untouched.
  """
  @spec redact(body :: binary() | nil, replacements :: [replacement()]) :: binary() | nil
  def redact(nil, _replacements), do: nil
  def redact(body, []), do: body

  def redact(body, replacements) when is_binary(body) do
    Enum.reduce(replacements, body, fn {original, stored}, acc ->
      encoded = Enum.uniq([encode(original), escaped_slashes(original)])

      if Enum.any?(encoded, &String.contains?(acc, &1)),
        do: String.replace(acc, encoded, encode(stored)),
        else: reencode(acc, original, stored)
    end)
  end

  defp collect(value, [], name, kind) when is_binary(value), do: [{kind, name, value}]
  defp collect(_value, [], _name, _kind), do: []

  defp collect(%{} = map, [key | rest], _name, kind) when is_binary(key),
    do: map |> Map.get(key) |> collect(rest, key, kind)

  defp collect(list, [:each | rest], name, kind) when is_list(list),
    do: Enum.flat_map(list, &collect(&1, rest, name, kind))

  defp collect(%{} = map, [{:where, key, value} | rest], name, kind) do
    if Map.get(map, key) == value, do: collect(map, rest, name, kind), else: []
  end

  defp collect(%{} = map, [:values | rest], _name, kind),
    do: Enum.flat_map(map, fn {key, value} -> collect(value, rest, key, kind) end)

  defp collect(_value, _path, _name, _kind), do: []

  defp replacement({_kind, _name, ""}), do: []

  defp replacement({kind, name, value}) do
    # Already redacted by the generic pass (a `Bearer <token>` header value):
    # what is left carries no secret, and its fingerprint would identify none.
    if String.contains?(value, "[REDACTED"), do: [], else: replace(kind, name, value)
  end

  defp replace(:secret, _name, value), do: [{value, marker(value)}]

  defp replace(:header, name, value) do
    if credential_header?(name), do: [{value, marker(value)}], else: []
  end

  defp replace(:url, _name, value) do
    case redact_url(value) do
      ^value -> []
      stored -> [{value, stored}]
    end
  end

  # Userinfo and credential-named query values only. Anything that does not
  # parse as an absolute URL is left alone: it names no server Ixway could
  # tell apart from prose.
  defp redact_url(value) do
    case URI.new(value) do
      {:ok, %URI{scheme: scheme, host: host} = uri} when is_binary(scheme) and is_binary(host) ->
        uri
        |> redact_userinfo(value)
        |> redact_query(uri)

      _unparsed ->
        value
    end
  end

  defp redact_userinfo(%URI{userinfo: nil}, value), do: value

  defp redact_userinfo(%URI{userinfo: userinfo}, value),
    do: String.replace(value, userinfo <> "@", marker(userinfo) <> "@", global: false)

  defp redact_query(value, %URI{query: nil}), do: value

  defp redact_query(value, %URI{query: query}) do
    redacted = query |> String.split("&") |> Enum.map_join("&", &redact_parameter/1)
    String.replace(value, "?" <> query, "?" <> redacted, global: false)
  end

  defp redact_parameter(pair) do
    with [name, secret] when secret != "" <- String.split(pair, "=", parts: 2),
         true <- Regex.match?(@credential_name, name) do
      name <> "=" <> marker(secret)
    else
      _not_a_credential -> pair
    end
  end

  defp marker(secret), do: "[REDACTED:fp:" <> Ixway.Observe.credential_fingerprint(secret) <> "]"

  defp encode(value), do: Jason.encode!(value)

  # Some encoders (PHP's, older JavaScript minifiers) escape `/`.
  defp escaped_slashes(value), do: value |> encode() |> String.replace("/", "\\/")

  # Reached only when the encoded value is absent from the bytes: usually a
  # body that never held it (a response that does not restate the request),
  # which is returned untouched; rarely one that escaped it unusually.
  defp reencode(body, original, stored) do
    with {:ok, decoded} <- Object.decode(body),
         swapped when swapped != decoded <- swap(decoded, original, stored) do
      Jason.encode!(swapped)
    else
      # Not a JSON object (an SSE stream, whose events were searched as bytes
      # above), or a body without the value.
      _unchanged -> body
    end
  end

  defp swap(value, original, stored) when value == original, do: stored

  defp swap(%{} = map, original, stored),
    do: Map.new(map, fn {key, value} -> {key, swap(value, original, stored)} end)

  defp swap(list, original, stored) when is_list(list),
    do: Enum.map(list, &swap(&1, original, stored))

  defp swap(value, _original, _stored), do: value
end
