defmodule Ixway.Observe.MCPDeclarations do
  @moduledoc """
  The remote MCP servers a request declares to its provider, reduced to what
  may be kept (ADR-0296).

  Two APIs let a client hand the provider an MCP server to reach on the
  model's behalf:

    * **Anthropic Messages** — a top-level `mcp_servers[]` entry
      `{type: "url", url, name, authorization_token}`, matched by a `tools[]`
      entry of type `mcp_toolset` naming it.
    * **OpenAI Responses** — a `tools[]` entry of type `mcp`: `server_label`
      and one of `server_url`, `connector_id` (an OpenAI-hosted connector) or
      `tunnel_id` (a private server behind OpenAI's tunnel client), with
      optional `authorization` and `headers`.

  ## What is kept

  Per declared server, in request order: the provider, its label, the URL's
  **origin** (`Ixway.Observe.NetworkTargets.Address.origin/2`: scheme, host,
  non-default port, never userinfo, path, query or fragment), a connector's
  id, the transport (`"url"`, `"connector"`, `"tunnel"` or `"unknown"`) and
  whether authentication was supplied (`auth_mode`).

  `auth_mode` is decided from which fields are present, never from a value:

    * `"token"` — a bearer token (`authorization_token`, `authorization`), or
      a credential in the URL itself (userinfo, a credential-named query
      parameter).
    * `"headers"` — headers whose names mark a credential
      (`Ixway.Security.BodyCredentials.credential_header?/1`).
    * `"none"` — none of those.
    * `"unknown"` — a credential field of the wrong type, or headers none of
      whose names is recognisable as a credential.

  So it reads the same from the client's raw body and from the protected one
  settlement stores, where each value is a `[REDACTED:fp:…]` marker.

  ## What is never kept

  A token, an `authorization` value, any header value **or name**, a
  `tunnel_id` (an account-scoped identifier), `server_description` (client
  free text), a URL's path or query, and the tool filters. Nothing here is
  hashed or fingerprinted: a fingerprint of a token is the credential
  namespace's business (`BodyCredentials`), not this record's.

  Every kept string a client or provider chose is bounded as
  `Ixway.Gateway.CaptureContext` bounds its assertions — at most 255 bytes of
  valid UTF-8 with no control characters, else nil — because one over-long
  value in a `varchar` column fails the whole ledger batch insert.

  ## Declared is not connected

  A declaration says what the client asked the provider to reach, not that it
  was reached. Only a provider's `mcp_tool_use` / `mcp_call` (or tool listing)
  proves contact. A request that went out through translation is not read
  here at all: the provider never received the field (`declared?/1`).
  """

  alias Ixway.Gateway.CaptureContext
  alias Ixway.Observe.NetworkTargets.Address
  alias Ixway.Security.BodyCredentials

  @typedoc "One declared server, as stored in `request_mcp_servers`."
  @type t :: %{
          ordinal: non_neg_integer(),
          provider: String.t(),
          label: String.t() | nil,
          origin: String.t() | nil,
          connector_id: String.t() | nil,
          transport: String.t(),
          auth_mode: String.t()
        }

  @providers %{anthropic: "anthropic", responses: "openai"}
  @transports ~w(url connector tunnel unknown)
  @auth_modes ~w(none token headers unknown)

  # A provider accepts a handful; a body is client-controlled, so the rows
  # one request can add are bounded whatever it claims.
  @max_servers 64

  @doc "Every `transport` a declaration can have."
  @spec transports() :: [String.t()]
  def transports, do: @transports

  @doc "Every `auth_mode` a declaration can have."
  @spec auth_modes() :: [String.t()]
  def auth_modes, do: @auth_modes

  @doc "The provider each declaring dialect speaks to."
  @spec provider(dialect :: atom()) :: String.t() | nil
  def provider(dialect), do: Map.get(@providers, dialect)

  @doc """
  The servers a decoded request declares, for its ingress `dialect`.

  `[]` for any other dialect, a body that is not an object, or one without
  declarations. Malformed entries are skipped; an entry with an unreadable
  field keeps the rest with that field nil.
  """
  @spec from_request(decoded :: term(), dialect :: atom()) :: [t()]
  def from_request(%{} = decoded, :anthropic) do
    decoded
    |> Map.get("mcp_servers")
    |> entries(fn _entry -> true end)
    |> number(&anthropic/1)
  end

  def from_request(%{} = decoded, :responses) do
    decoded
    |> Map.get("tools")
    |> entries(&(Map.get(&1, "type") == "mcp"))
    |> number(&responses/1)
  end

  def from_request(_decoded, _dialect), do: []

  @doc """
  True when an envelope's request reached its provider as the client wrote
  it: passthrough egress. A translated request's provider never saw the
  declaration.
  """
  @spec declared?(egress_path :: atom() | nil) :: boolean()
  def declared?(egress_path), do: egress_path in [nil, :passthrough]

  defp entries(list, keep?) when is_list(list),
    do: list |> Enum.filter(&(is_map(&1) and keep?.(&1))) |> Enum.take(@max_servers)

  defp entries(_not_a_list, _keep?), do: []

  defp number(entries, read) do
    entries
    |> Enum.with_index()
    |> Enum.map(fn {entry, ordinal} -> Map.put(read.(entry), :ordinal, ordinal) end)
  end

  defp anthropic(entry) do
    url = Map.get(entry, "url")

    %{
      provider: "anthropic",
      label: bound(Map.get(entry, "name")),
      origin: Address.origin(url),
      connector_id: nil,
      # `url` is the only type the API defines; another is not guessed at.
      transport: if(Map.get(entry, "type", "url") == "url", do: "url", else: "unknown"),
      auth_mode: auth_mode([Map.get(entry, "authorization_token", :absent)], :absent, url)
    }
  end

  defp responses(entry) do
    url = Map.get(entry, "server_url")
    {transport, connector_id} = responses_transport(entry)

    %{
      provider: "openai",
      label: bound(Map.get(entry, "server_label")),
      origin: if(transport == "url", do: Address.origin(url)),
      connector_id: connector_id,
      transport: transport,
      auth_mode:
        auth_mode(
          [Map.get(entry, "authorization", :absent)],
          Map.get(entry, "headers", :absent),
          url
        )
    }
  end

  # One of the three is required; the first present names the transport.
  defp responses_transport(entry) do
    cond do
      present?(entry["server_url"]) -> {"url", nil}
      present?(entry["connector_id"]) -> {"connector", bound(entry["connector_id"])}
      present?(entry["tunnel_id"]) -> {"tunnel", nil}
      true -> {"unknown", nil}
    end
  end

  defp present?(value), do: is_binary(value) and value != ""

  defp auth_mode(tokens, headers, url) do
    token = token_mode(tokens)
    header = header_mode(headers)

    cond do
      token == "token" or url_credential?(url) -> "token"
      header == "headers" -> "headers"
      "unknown" in [token, header] -> "unknown"
      true -> "none"
    end
  end

  defp token_mode(values) do
    Enum.reduce(values, "none", fn
      value, _mode when is_binary(value) and value != "" -> "token"
      value, mode when value in [:absent, nil, ""] -> mode
      _wrong_type, "none" -> "unknown"
      _wrong_type, mode -> mode
    end)
  end

  defp header_mode(headers) when headers in [:absent, nil], do: "none"
  defp header_mode(headers) when headers == %{}, do: "none"

  defp header_mode(%{} = headers) do
    if Enum.any?(Map.keys(headers), &BodyCredentials.credential_header?/1),
      do: "headers",
      else: "unknown"
  end

  defp header_mode(_wrong_type), do: "unknown"

  # Userinfo, or a credential-named query parameter with a value — raw or
  # already a redaction marker, the name is what is read.
  defp url_credential?(url) when is_binary(url) do
    case String.split(url, "://", parts: 2) do
      [_scheme, rest] ->
        [authority | _] = String.split(rest, ["/", "?", "#"], parts: 2)
        String.contains?(authority, "@") or query_credential?(rest)

      [_no_scheme] ->
        false
    end
  end

  defp url_credential?(_url), do: false

  defp query_credential?(rest) do
    [before_fragment | _] = String.split(rest, "#", parts: 2)

    case String.split(before_fragment, "?", parts: 2) do
      [_path, query] -> query |> String.split("&") |> Enum.any?(&query_credential_pair?/1)
      [_no_query] -> false
    end
  end

  defp query_credential_pair?(pair) do
    case String.split(pair, "=", parts: 2) do
      [name, value] when value != "" -> BodyCredentials.credential_header?(name)
      _no_value -> false
    end
  end

  defp bound(value) when is_binary(value) and value != "", do: CaptureContext.bound(value)
  defp bound(_value), do: nil
end
