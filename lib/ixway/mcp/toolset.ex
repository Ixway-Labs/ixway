defmodule Ixway.MCP.Toolset do
  @moduledoc """
  A group of MCP tools. The registry lists a toolset's tools to a caller only
  when the grant scope and required action pass, and checks again on call.

  `call/3` returns `{:ok, structured}` (a JSON-encodable map, also rendered
  as text by the server) or `{:error, message}`, which the server returns as
  a tool result with `isError: true`. Raise only for programmer errors.

  A tool may instead return `{:elicit, elicitation, structured}` when the
  call's `Ixway.MCP.Context` says `url_elicitation`: the protocol layer then
  answers with that URL elicitation, and with `structured` (which must carry
  the same URL as text) for any request that cannot take one.
  """

  @typedoc "A URL elicitation: what to tell the person, where, and its id."
  @type elicitation :: %{message: String.t(), url: String.t(), elicitation_id: String.t()}

  @callback tools() :: [Ixway.MCP.Tool.t()]
  @callback call(name :: String.t(), args :: map(), context :: Ixway.MCP.Context.t()) ::
              {:ok, map()} | {:error, String.t()} | {:elicit, elicitation(), map()}

  @doc """
  A further visibility condition the registry applies after the grant scope
  and `required_action`, for a toolset whose gate is not one action. It must
  not require fresh assurance, which a token's scope never has. Optional.
  """
  @callback visible?(tool :: Ixway.MCP.Tool.t(), context :: Ixway.MCP.Context.t()) :: boolean()
  @optional_callbacks visible?: 2
end
