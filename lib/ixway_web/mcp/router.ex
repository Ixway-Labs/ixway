defmodule IxwayWeb.MCP.Router do
  # Hidden from the docs: `use Phantom.Router` injects resource helpers whose
  # docs do not render. What follows is this module's documentation.
  #
  # The control MCP's `Phantom.Router` (ADR-0281 decision 2): Phantom speaks the
  # protocol, both eras (`2026-07-28` and the `initialize` era), and Ixway keeps
  # authentication, authority, audit and the tool table.
  #
  # `connect/2` runs once per HTTP request, before Phantom dispatches anything:
  #
  # 1. it authenticates the personal or OAuth bearer and reloads the
  #    holder's current scope (`Ixway.MCP.Tokens`), or answers 401 with
  #    `WWW-Authenticate: Bearer realm="ixway-mcp"`;
  # 2. it spends one call of the token's and the person's budgets
  #    (`Ixway.Accounts.AuthAttempts`), or the request is a 429;
  # 3. it gives Phantom the names of the tools this caller may see now
  #    (`Ixway.MCP.Registry.visible/1`) as the request's allow-list, so
  #    `tools/list` shows only those and `tools/call` refuses any other name
  #    with `-32602` before a handler runs. Such a refused call is audited as
  #    denied here, since no handler sees it.
  #
  # Every tool is served by `run_tool/2`, which goes through
  # `Ixway.MCP.Server.call/3`: the registry checks the tool again against
  # current authority before its toolset runs, and the call is audited.
  #
  # The tool table is `Ixway.MCP.Registry`'s. Phantom keeps tool definitions in
  # `:persistent_term`, so they are registered on the first request (and again
  # only when the configured toolset list changes, which tests do).
  #
  # No prompts, resources or agents are served yet. `requestState` (the
  # `2026-07-28` multi-round-trip state) is encrypted with the endpoint's
  # `secret_key_base` under its own salt and bound to the token holder and
  # token, so a blob issued to one token is refused on any other.
  #
  # `run_tool/2` gives the toolset what only the protocol layer knows: the
  # public base URL for absolute links, whether this request may be answered
  # with a URL elicitation (a `2026-07-28` request that declares URL
  # elicitation), and, on the retry after one, the elicitation ids Phantom
  # decrypted from `requestState`. A tool result carrying `:elicitation` is
  # answered as `{:elicitation_required, _}` (an `input_required` result)
  # only for such a request; any other request gets the result itself, whose
  # text carries the same link. The `initialize` era's `-32042` error is
  # never produced (ADR-0281 decision 6).
  @moduledoc false

  use Phantom.Router,
    name: "ixway-control",
    secret_key_base: {IxwayWeb.Endpoint, :config, [:secret_key_base]},
    request_state_salt: "ixway control-mcp request_state v1"

  alias Ixway.Accounts.{AuthAttempts, Scope}
  alias Ixway.MCP.{Context, Registry, Server, Tokens, Tool}
  alias Ixway.Security.Bearer
  alias IxwayWeb.MCP.{OAuth, Transport}
  alias Phantom.Session

  @meta_version "io.modelcontextprotocol/protocolVersion"
  @meta_client "io.modelcontextprotocol/clientInfo"

  @doc """
  The `WWW-Authenticate` challenge on a 401. OAuth's protected-resource
  metadata (RFC 9728 `resource_metadata`) is added to this challenge, and
  only here, when Ixway serves that metadata.
  """
  @spec www_authenticate() :: String.t()
  defdelegate www_authenticate(), to: OAuth, as: :challenge

  @impl Phantom.Router
  def instructions(_session), do: {:ok, Server.instructions()}

  @impl Phantom.Router
  def server_info(_session), do: {:ok, Server.server_info()}

  @impl Phantom.Router
  def connect(%Session{} = session, %Plug.Conn{} = conn) do
    with {:ok, grant, scope} <- authenticate(conn),
         :ok <- check_budget(grant) do
      :ok = ensure_tools()
      context = context(grant, scope, conn)
      visible = context |> Registry.visible() |> Enum.map(& &1.name)
      :ok = audit_refused_call(conn.body_params, visible, context)

      {:ok,
       session
       |> Session.assign(%{
         context: context,
         request_state_principal: principal(grant),
         initialize: match?(%{"method" => "initialize"}, conn.body_params)
       })
       |> Session.allow_tools(visible)
       |> Session.allow_prompts([])
       |> Session.allow_resource_templates([])
       |> Session.allow_agents([])}
    else
      :unauthorized ->
        {:unauthorized, www_authenticate()}

      :rate_limited ->
        Transport.mark_rate_limited()
        {:error, "rate limited"}
    end
  end

  # Phantom remembers what a legacy `initialize` declared (client info and
  # capabilities, both client-supplied) in a node-local table for a day, for
  # session features this server does not offer: no GET stream, no legacy
  # elicitation. Dropping the row once the request ends keeps the legacy era
  # as stateless as the current one, so repeated `initialize` calls cannot
  # grow node memory. `Phantom.SessionMeta` is internal to the pinned
  # version; the transport test fails if the row survives.
  @impl Phantom.Router
  def disconnect(%Session{assigns: %{initialize: true}} = session) do
    Phantom.SessionMeta.delete(nil, session.id)
    {:ok, session}
  end

  # A request refused before `connect/2` succeeded has no session.
  def disconnect(session), do: {:ok, session}

  @doc false
  # The one handler behind every tool: Phantom has already refused names
  # outside the allow-list, and `Server.call/3` checks the tool again.
  def run_tool(args, %Session{request: %{spec: %{name: name}}} = session) do
    context = %{
      session.assigns.context
      | client: client(session.client_info),
        base_url: IxwayWeb.Endpoint.url(),
        url_elicitation: url_elicitation?(session),
        request_state: request_state(session.state)
    }

    case Server.call(name, args, context) do
      {:ok, %{elicitation: elicitation} = result} ->
        elicit_or_reply(elicitation, Map.delete(result, :elicitation), session)

      {:ok, result} ->
        {:reply, result, session}

      {:error, :unknown_tool} ->
        {:error, %{code: -32_602, message: "Unknown tool: " <> String.slice(name, 0, 128)},
         session}

      {:error, :internal} ->
        {:error, %{code: -32_603, message: "Internal error"}, session}
    end
  end

  # ADR-0281 decision 6: a URL elicitation only for a `2026-07-28` request
  # that declares URL elicitation itself. Phantom answers
  # `{:elicitation_required, _}` in the `initialize` era with the `-32042`
  # error, which a stateless server cannot know those clients support, so
  # every other request gets the result, whose text carries the same link.
  defp elicit_or_reply(elicitation, result, session) do
    if url_elicitation?(session),
      do: {:elicitation_required, [Phantom.Elicit.url(elicitation)]},
      else: {:reply, result, session}
  end

  defp url_elicitation?(session) do
    Session.stateless?(session) and
      Session.elicitation_supported?(
        session,
        Phantom.Elicit.url(%{message: "", url: "", elicitation_id: ""})
      )
  end

  # Phantom re-runs a tool after a completed URL elicitation with the ids it
  # issued, decrypted from `requestState` bound to this tool and token.
  defp request_state(%{elicitation_ids: ids} = state) when is_list(ids), do: state
  defp request_state(_state), do: nil

  defp authenticate(conn) do
    with token when is_binary(token) <-
           conn |> Plug.Conn.get_req_header("authorization") |> Bearer.single(),
         {:ok, grant} <- authenticate_bearer(String.trim(token)),
         %Scope{} = scope <- tokens().scope_for(grant) do
      {:ok, grant, scope}
    else
      _missing_or_invalid -> :unauthorized
    end
  end

  defp authenticate_bearer("ixo_" <> _ = token),
    do: Tokens.authenticate_oauth(token, OAuth.resource())

  defp authenticate_bearer(token), do: tokens().authenticate(token)

  # Per token and per person, so several tokens cannot multiply one
  # person's budget.
  defp check_budget(grant) do
    if AuthAttempts.allow?(:mcp_token, grant.token_id) and
         AuthAttempts.allow?(:mcp_user, grant.user_id),
       do: :ok,
       else: :rate_limited
  end

  defp context(grant, scope, conn) do
    %Context{
      scope: scope,
      grant: grant,
      now: DateTime.utc_now(),
      correlation_id: Ecto.UUID.generate(),
      protocol_version: protocol_version(conn),
      client: client(get_in(conn.body_params, ["params", "_meta", @meta_client]))
    }
  end

  # A `requestState` blob decrypts only for the holder and token it was
  # issued to.
  defp principal(grant), do: {:ixm, grant.user_id, grant.token_id}

  # A call Phantom will refuse before any handler runs is still a refused
  # call, audited as `Server.call/3` would audit it.
  defp audit_refused_call(
         %{"method" => "tools/call", "id" => _id, "params" => %{"name" => name} = params},
         visible,
         context
       ) do
    if name in visible,
      do: :ok,
      else: Server.deny(context, name, Map.get(params, "arguments") || %{})
  end

  defp audit_refused_call(_body, _visible, _context), do: :ok

  defp protocol_version(conn) do
    with nil <- get_in(conn.body_params, ["params", "_meta", @meta_version]),
         [] <- Plug.Conn.get_req_header(conn, "mcp-protocol-version") do
      case conn.body_params do
        %{"method" => "initialize", "params" => %{"protocolVersion" => version}}
        when is_binary(version) ->
          version

        _other ->
          nil
      end
    else
      [version | _] -> version
      version when is_binary(version) -> version
      _other -> nil
    end
  end

  defp client(%{} = info), do: info
  defp client(_info), do: %{}

  # Phantom keeps tool definitions per router in `:persistent_term`, and
  # merges what is added. The registry's table is fixed in production, so
  # this writes once per node; tests that swap toolsets add theirs, and the
  # per-request allow-list keeps any other table's tools out of reach.
  defp ensure_tools do
    toolsets = Registry.toolsets()

    if :persistent_term.get({__MODULE__, :toolsets}, nil) != toolsets do
      Phantom.Cache.add_tool(
        __MODULE__,
        for({_toolset, tool} <- Registry.tools(), do: spec(tool))
      )

      :persistent_term.put({__MODULE__, :toolsets}, toolsets)
    end

    :ok
  end

  @doc false
  # A registry tool as Phantom's tool spec. Annotations are client hints only.
  @spec spec(tool :: Tool.t()) :: map()
  def spec(%Tool{annotations: annotations} = tool) do
    %{
      name: tool.name,
      description: tool.description,
      handler: __MODULE__,
      function: :run_tool,
      input_schema: tool.input_schema,
      output_schema: tool.output_schema,
      title: tool.title || annotations["title"],
      read_only: annotations["readOnlyHint"],
      destructive: annotations["destructiveHint"],
      idempotent: annotations["idempotentHint"],
      open_world: annotations["openWorldHint"]
    }
  end

  defp tokens, do: Application.get_env(:ixway, __MODULE__, [])[:tokens] || Ixway.MCP.Tokens
end
