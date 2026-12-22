defmodule Ixway.MCP.Context do
  @moduledoc """
  One MCP call's caller: the holder's current scope and the token grant.

  `scope` is the holder's ordinary human scope without a browser session, so
  any action that needs fresh assurance (every write) is refused by
  `Ixway.Access` itself. Toolsets must still narrow projects with
  `Ixway.MCP.Grant.narrow/2`.

  The protocol layer also fills in what a toolset cannot learn itself:

    * `base_url`: this installation's public URL, for absolute links in a
      result (the core does not reach the web endpoint). `nil` leaves links
      relative.
    * `url_elicitation`: whether this request may be answered with a URL
      elicitation, which only a `2026-07-28` request that declares URL
      elicitation can be.
    * `request_state`: what a retried `2026-07-28` call carries back after
      the client completed an elicitation (`%{elicitation_ids: [...]}`), or
      `nil` on a first call.
  """

  @enforce_keys [:scope, :grant, :now, :correlation_id]
  defstruct [
    :scope,
    :grant,
    :now,
    :correlation_id,
    :protocol_version,
    :base_url,
    :request_state,
    client: %{},
    url_elicitation: false
  ]

  @type t :: %__MODULE__{
          scope: Ixway.Accounts.Scope.t(),
          grant: Ixway.MCP.Grant.t(),
          now: DateTime.t(),
          correlation_id: Ecto.UUID.t(),
          protocol_version: String.t() | nil,
          base_url: String.t() | nil,
          request_state: map() | nil,
          client: map(),
          url_elicitation: boolean()
        }

  @doc "An absolute link to an Ixway path when the base URL is known, else the path."
  @spec url(context :: t(), path :: String.t()) :: String.t()
  def url(%__MODULE__{base_url: base}, "/" <> _ = path) when is_binary(base),
    do: String.trim_trailing(base, "/") <> path

  def url(%__MODULE__{}, path), do: path
end
