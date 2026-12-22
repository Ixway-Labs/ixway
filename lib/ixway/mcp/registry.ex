defmodule Ixway.MCP.Registry do
  @moduledoc """
  The control MCP's tool table (ADR-0281 decision 4): which tools exist, which
  a caller may see, and the one place a call reaches a toolset.

  A tool is visible only when the token grants its `grant_scope` and the
  holder currently has its `required_action` — globally, or in a project the
  token covers. The Phantom router (IxwayWeb.MCP.Router) gives Phantom the
  visible names as each request's allow-list (Phantom lists them sorted by name), and `call/3`
  checks the named tool again before calling its toolset, so a lowered role,
  a removed grant, a revocation or an expiry takes effect on the next call. A
  hidden tool is answered exactly as an unknown one, so a caller cannot probe
  for tools it may not use.

  Every result is capped at #{div(48 * 1024, 1024)} KB of encoded structured content. Redaction is
  the toolset's: `Ixway.Security.Redact` also replaces UUIDs, emails and
  addresses, which a result must carry for the harness to call again, so it
  cannot run over whole results here.

  The toolset list is fixed. Tests may replace it with
  `config :ixway, Ixway.MCP.Registry, toolsets: [...]`; nothing else should.
  """

  alias Ixway.Access
  alias Ixway.MCP.{Context, Grant, Tool}

  @toolsets [
    Ixway.MCP.Toolsets.Usage,
    Ixway.MCP.Toolsets.Efficiency,
    Ixway.MCP.Toolsets.AdminSetup,
    Ixway.MCP.Toolsets.AdminPlan
  ]
  @max_result 48 * 1024
  @too_large "Result too large; narrow the request (fewer rows, a shorter window)."

  @typedoc """
  A `tools/call` result, in the shape `Phantom.Tool.response/1` passes
  through. `elicitation` (never sent as such) asks the protocol layer to
  answer with a URL elicitation instead, where the request allows one; the
  result itself carries the same link as text for every other request.
  """
  @type call_result :: %{
          required(:content) => [map()],
          required(:isError) => boolean(),
          optional(:structuredContent) => map(),
          optional(:elicitation) => Ixway.MCP.Toolset.elicitation()
        }

  @doc "The toolsets served, in table order."
  @spec toolsets() :: [module()]
  def toolsets do
    :ixway
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:toolsets, @toolsets)
  end

  @doc "Every tool with the toolset that serves it, in table order."
  @spec tools() :: [{module(), Tool.t()}]
  def tools, do: for(toolset <- toolsets(), tool <- toolset.tools(), do: {toolset, tool})

  @doc "The tools this caller may see now, in table order."
  @spec visible(context :: Context.t()) :: [Tool.t()]
  def visible(%Context{} = context) do
    Access.pass(fn ->
      for {toolset, tool} <- tools(), visible?(toolset, tool, context), do: tool
    end)
  end

  @doc """
  Calls a tool for this caller after checking that it is still visible.

  `{:error, :unknown_tool}` covers both a name no toolset serves and a tool
  this caller may not use. A toolset's `{:error, message}` is a tool result
  with `isError: true`, as is a result over the size cap.
  """
  @spec call(name :: String.t(), args :: map(), context :: Context.t()) ::
          {:ok, call_result()} | {:error, :unknown_tool}
  def call(name, args, %Context{} = context) when is_binary(name) and is_map(args) do
    with {toolset, tool} <- lookup(name),
         true <- Access.pass(fn -> visible?(toolset, tool, context) end) do
      {:ok, toolset.call(name, args, context) |> result()}
    else
      _unknown_or_hidden -> {:error, :unknown_tool}
    end
  end

  defp lookup(name), do: Enum.find(tools(), fn {_toolset, tool} -> tool.name == name end)

  defp visible?(
         toolset,
         %Tool{grant_scope: grant_scope, required_action: action} = tool,
         %Context{grant: grant} = context
       ),
       do:
         Grant.has?(grant, grant_scope) and holds?(action, context) and
           toolset_visible?(toolset, tool, context)

  # A toolset's own further condition (`c:Ixway.MCP.Toolset.visible?/2`).
  defp toolset_visible?(toolset, tool, context) do
    if function_exported?(toolset, :visible?, 2),
      do: toolset.visible?(tool, context),
      else: true
  end

  defp holds?(nil, _context), do: true

  defp holds?(action, %Context{scope: scope, grant: grant}) do
    # `Access.projects/2` ignores fresh assurance, so each candidate project
    # is checked with `allowed?/3`, which a sessionless scope fails for any
    # sensitive action.
    Access.allowed?(scope, action, nil) or
      grant
      |> Grant.narrow(Access.projects(scope, action))
      |> Enum.any?(&Access.allowed?(scope, action, &1))
  end

  defp result({:ok, structured}) when is_map(structured) do
    text = Jason.encode!(structured)

    # The cap measures one copy: `structuredContent` repeats the text item.
    if byte_size(text) > @max_result do
      error_result(@too_large)
    else
      %{content: [%{type: "text", text: text}], structuredContent: structured, isError: false}
    end
  end

  defp result({:elicit, %{} = elicitation, structured}) when is_map(structured) do
    case result({:ok, structured}) do
      %{isError: false} = ok -> Map.put(ok, :elicitation, elicitation)
      error -> error
    end
  end

  defp result({:error, message}) when is_binary(message), do: error_result(message)

  defp error_result(message),
    do: %{content: [%{type: "text", text: message}], isError: true}
end
