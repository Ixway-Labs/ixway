defmodule Ixway.Observe.ToolSource do
  @moduledoc """
  Where a tool came from: an MCP server, the harness's own built-ins, or a
  function the calling application defined.

  The gateway sees only what a harness sends the model. For a client-side
  server that is a **name the harness built from the server's name**, and
  each harness builds it its own way; this module reads that name. Two
  sources state more, and are read elsewhere: a request can declare a
  remote server to its provider as a field (Anthropic `mcp_servers[]`, a
  Responses `mcp` tool), kept as origin, transport and auth mode by
  `Ixway.Observe.MCPDeclarations` (ADR-0296); and Codex's telemetry names
  each MCP call's transport origin (`Ixway.Execution.OTLPLogs`). For every
  other server the name is all there is.

  The classification is a pure function of the stored `tool_name`, the
  session's harness and the use block's type, so every reader classifies
  history the same way without a migration or a reingest, and a corrected
  rule reclassifies the past.

  ## Naming conventions recognized

  | Spelling | Harnesses | Example |
  |---|---|---|
  | `mcp__<server>__<tool>` | Claude Code, Codex (namespace joined), Cline SDK | `mcp__github__create_issue` |
  | `mcp_<server>_<tool>` | Cursor, Gemini CLI, VS Code Copilot | `mcp_linear_list_issues` |
  | `mcp--<server>--<tool>` | Roo Code | `mcp--github--create_issue` |
  | `use_mcp_tool` / `access_mcp_resource` | Cline (server in the arguments) | |
  | `<server>_<tool>` | OpenCode (only outside its built-ins) | `context7_resolve-library-id` |

  The server half ends at the first separator. A server whose own name
  contains the separator is split early; a harness that mangles names this
  way leaves nothing better on the wire. OpenCode's convention has no
  prefix at all, so it is read only for sessions declared or inferred as
  OpenCode and only for names outside its built-in list, and is marked
  `naming: "inferred"`. Zed and Goose expose MCP tools under bare or
  extension-qualified names that cannot be told from built-ins by the name
  alone; they read as `builtin`/`function`.

  ## Transport is usually unknown, and says so

  Whether a client-side server runs over stdio or over HTTP is configuration
  the harness never forwards. `transport` is `"remote"` only where the wire
  proves it or the harness's naming does:

    * **`provider`** — an MCP call the model provider executed itself
      (Anthropic's MCP connector `mcp_tool_use`, OpenAI Responses `mcp_call`).
      Those servers are reached by URL from the provider; always remote.
    * **`connector`** — a vendor-hosted connector: Claude Code's
      `mcp__claude_ai_<Name>__` (claude.ai connectors) and Codex's
      `mcp__codex_apps__` (ChatGPT apps). Remote by construction.
    * **`ide`** — Claude Code's IDE bridge (`mcp__ide__`,
      `mcp__claude-vscode__`), a loopback server on the developer's machine.

  Every other server is `"unknown"`, never guessed from a familiar name: a
  `github` server is a local binary for one team and a remote endpoint for
  another.

  ## MCP helpers are harness tools

  `ListMcpResourcesTool`, Codex's `read_mcp_resource` and similar names are
  built-ins that *operate on* MCP servers. They are `kind: "mcp_helper"` so a
  reader can count them beside MCP calls without crediting them to a server.
  """

  @typedoc """
  A classified tool name.

    * `kind` — `"mcp"`, `"mcp_helper"`, `"builtin"` (a coding harness's own
      tool) or `"function"` (defined by the calling application).
    * `server` — the server's key as spelled on the wire, `nil` when the
      name does not carry it.
    * `label` — the server as a reader would name it (`"claude.ai Gmail"`).
    * `tool` — the tool's own name, without the server prefix.
    * `origin` — `"configured"`, `"connector"`, `"plugin"`, `"ide"`,
      `"provider"`, or `nil` outside MCP.
    * `transport` — `"remote"`, `"local"`, `"unknown"`, or `nil` outside MCP.
    * `naming` — the convention matched, `"inferred"` for prefix-free reads.
  """
  @type t :: %{
          kind: String.t(),
          server: String.t() | nil,
          label: String.t() | nil,
          tool: String.t(),
          origin: String.t() | nil,
          transport: String.t() | nil,
          naming: String.t() | nil
        }

  @kinds ~w(mcp mcp_helper builtin function)
  @origins ~w(configured connector plugin ide provider)
  @transports ~w(remote local unknown)

  # The block types a provider emits when it ran the MCP call itself.
  @provider_blocks ~w(mcp_tool_use mcp_call)

  # Coding harnesses whose non-MCP tools are their own built-ins. In any
  # other session (an SDK application, `other`) a non-MCP tool is the
  # application's function, unless it is a known built-in name.
  # Every harness a client can declare (`Ixway.Observe.Harness`) is one.
  @coding_harnesses ~w(claude_code codex cursor opencode pi lemieux aider cline roo_code
                       kilo_code continue zed goose copilot_vscode copilot_cli crush droid
                       qwen_code junie oh_my_pi gemini_cli)

  @mcp_helpers MapSet.new(~w(
    ListMcpResourcesTool ReadMcpResourceTool WaitForMcpServers
    list_mcp_resources list_mcp_resource_templates read_mcp_resource
    CallMcpTool FetchMcpResource ListMcpResources
  ))

  @cline_tools MapSet.new(~w(use_mcp_tool access_mcp_resource))

  # Built-in names of harnesses whose MCP names cannot be distinguished by a
  # prefix (OpenCode), plus the commonest built-ins elsewhere so an `other`
  # session running a known harness's tools still reads them as built-in.
  @opencode_builtins MapSet.new(~w(
    bash shell read edit write glob grep list patch multiedit apply_patch
    webfetch websearch codesearch todowrite todoread task skill question lsp
    plan invalid batch
  ))

  @known_builtins MapSet.new(~w(
    Agent Task AskUserQuestion Bash Edit Glob Grep Read Write NotebookEdit
    WebFetch WebSearch Skill ToolSearch TodoWrite TaskCreate TaskGet TaskList
    TaskUpdate TaskStop TaskOutput EnterPlanMode ExitPlanMode EnterWorktree
    ExitWorktree Monitor LSP PowerShell CronCreate CronDelete CronList
    ScheduleWakeup RemoteTrigger SendMessage ListAgents Workflow MultiEdit LS
    shell local_shell exec_command write_stdin apply_patch update_plan
    view_image web_search tool_search request_user_input request_permissions
    spawn_agent wait_agent send_message followup_task interrupt_agent
    list_agents exec wait
    glob grep_search list_directory read_file read_many_files
    run_shell_command write_file replace google_web_search web_fetch
    write_todos codebase_search run_terminal_cmd edit_file file_search list_dir
    delete_file
  ))

  @doc "Every `kind` a classification can have, for a filter's options."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "Every MCP `origin`."
  @spec origins() :: [String.t()]
  def origins, do: @origins

  @doc "Every MCP `transport`."
  @spec transports() :: [String.t()]
  def transports, do: @transports

  @doc "The use-block types that mean the provider executed the MCP call."
  @spec provider_block_types() :: [String.t()]
  def provider_block_types, do: @provider_blocks

  @doc """
  Classifies one tool name.

  `harness` is the session's harness (`Ixway.Observe.Harness.names/0`) or
  `nil`; `block_type` is the use block's stored type, which marks a call the
  provider executed (`provider_block_types/0`).
  """
  @spec classify(
          tool_name :: String.t(),
          harness :: String.t() | nil,
          block_type :: String.t() | nil
        ) :: t()
  def classify(tool_name, harness \\ nil, block_type \\ nil)

  def classify(name, harness, block_type) when is_binary(name) do
    case mcp(name, harness) do
      %{} = mcp -> provider(mcp, block_type)
      nil -> non_mcp(name, harness, block_type)
    end
  end

  @doc "True when the classification belongs to an MCP server."
  @spec mcp?(t()) :: boolean()
  def mcp?(%{kind: "mcp"}), do: true
  def mcp?(_classification), do: false

  # A provider-executed call is remote whatever its name said.
  defp provider(mcp, block_type) when block_type in @provider_blocks,
    do: %{mcp | origin: "provider", transport: "remote"}

  defp provider(mcp, _block_type), do: mcp

  # A provider MCP call whose name carries no server is still MCP.
  defp non_mcp(name, _harness, block_type) when block_type in @provider_blocks,
    do: server(nil, name, "provider", "remote", "provider")

  defp non_mcp(name, harness, _block_type) do
    kind =
      cond do
        MapSet.member?(@mcp_helpers, name) -> "mcp_helper"
        harness in @coding_harnesses -> "builtin"
        MapSet.member?(@known_builtins, name) -> "builtin"
        true -> "function"
      end

    %{
      kind: kind,
      server: nil,
      label: nil,
      tool: name,
      origin: nil,
      transport: nil,
      naming: nil
    }
  end

  # `mcp__<server>__<tool>`: only the first two separators are structural.
  defp mcp("mcp__" <> rest, _harness) do
    case String.split(rest, "__", parts: 2) do
      [server, tool] when server != "" and tool != "" -> double_underscore(server, tool)
      _unqualified -> nil
    end
  end

  defp mcp("mcp--" <> rest, _harness) do
    case String.split(rest, "--", parts: 2) do
      [server, tool] when server != "" and tool != "" ->
        server(server, tool, "configured", "unknown", "roo")

      _unqualified ->
        nil
    end
  end

  defp mcp("mcp_" <> rest, _harness) do
    case String.split(rest, "_", parts: 2) do
      [server, tool] when server != "" and tool != "" ->
        server(server, tool, "configured", "unknown", "single_underscore")

      _unqualified ->
        nil
    end
  end

  defp mcp(name, harness) do
    cond do
      MapSet.member?(@cline_tools, name) ->
        server(nil, name, "configured", "unknown", "cline")

      harness == "opencode" ->
        opencode(name)

      true ->
        nil
    end
  end

  defp opencode(name) do
    with false <- MapSet.member?(@opencode_builtins, name),
         [server, tool] when server != "" and tool != "" <- String.split(name, "_", parts: 2) do
      server(server, tool, "configured", "unknown", "inferred")
    else
      _builtin_or_unqualified -> nil
    end
  end

  defp double_underscore("claude_ai_" <> connector = server, tool) when connector != "" do
    %{
      server(server, tool, "connector", "remote", "double_underscore")
      | label: "claude.ai " <> String.replace(connector, "_", " ")
    }
  end

  defp double_underscore("plugin_" <> plugin_server = server, tool) when plugin_server != "" do
    %{
      server(server, tool, "plugin", "unknown", "double_underscore")
      | label: "plugin " <> plugin_server
    }
  end

  defp double_underscore("codex_apps" = server, tool) do
    # The connector is the first segment of the tool half (the namespace
    # Codex builds is `mcp__codex_apps__<connector>`); label by it when it
    # is there, so twenty apps are not one row.
    case String.split(tool, "__", parts: 2) do
      [connector, app_tool] when connector != "" and app_tool != "" ->
        %{
          server(
            server <> "__" <> connector,
            app_tool,
            "connector",
            "remote",
            "double_underscore"
          )
          | label: "ChatGPT " <> connector
        }

      _bare ->
        %{
          server(server, tool, "connector", "remote", "double_underscore")
          | label: "ChatGPT apps"
        }
    end
  end

  defp double_underscore(server, tool) when server in ["ide", "claude-vscode"],
    do: server(server, tool, "ide", "local", "double_underscore")

  defp double_underscore(server, tool),
    do: server(server, tool, "configured", "unknown", "double_underscore")

  defp server(server, tool, origin, transport, naming) do
    %{
      kind: "mcp",
      server: server,
      label: server,
      tool: tool,
      origin: origin,
      transport: transport,
      naming: naming
    }
  end
end
