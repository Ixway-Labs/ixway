defmodule Ixway.Observe.ToolSourceTest do
  use ExUnit.Case, async: true

  alias Ixway.Observe.ToolSource

  describe "MCP naming conventions" do
    test "Claude Code and Codex spell mcp__<server>__<tool>; only two separators are structural" do
      assert %{kind: "mcp", server: "github", tool: "create_issue", origin: "configured"} =
               ToolSource.classify("mcp__github__create_issue", "claude_code")

      assert %{server: "srv", tool: "a__b"} = ToolSource.classify("mcp__srv__a__b")
    end

    test "a client-side server's transport is unknown, never guessed from its name" do
      assert %{transport: "unknown"} = ToolSource.classify("mcp__github__create_issue")
      assert %{transport: "unknown"} = ToolSource.classify("mcp__playwright__browser_click")
    end

    test "claude.ai connectors are remote and labeled by their display name" do
      assert %{
               kind: "mcp",
               server: "claude_ai_Google_Drive",
               label: "claude.ai Google Drive",
               tool: "read_file_content",
               origin: "connector",
               transport: "remote"
             } = ToolSource.classify("mcp__claude_ai_Google_Drive__read_file_content")
    end

    test "Codex apps are remote connectors, one server per app" do
      assert %{
               server: "codex_apps__gmail",
               label: "ChatGPT gmail",
               tool: "_send_email",
               origin: "connector",
               transport: "remote"
             } = ToolSource.classify("mcp__codex_apps__gmail___send_email", "codex")

      assert %{server: "codex_apps", label: "ChatGPT apps"} =
               ToolSource.classify("mcp__codex_apps__search", "codex")
    end

    test "plugin servers and the IDE bridge are recognized" do
      assert %{origin: "plugin", label: "plugin example_canvas", transport: "unknown"} =
               ToolSource.classify("mcp__plugin_example_canvas__read")

      assert %{origin: "ide", transport: "local", tool: "getDiagnostics"} =
               ToolSource.classify("mcp__ide__getDiagnostics")

      assert %{origin: "ide"} = ToolSource.classify("mcp__claude-vscode__getDiagnostics")
    end

    test "Cursor, Gemini CLI and Copilot spell mcp_<server>_<tool>" do
      assert %{kind: "mcp", server: "cursor-browser-extension", tool: "browser_type"} =
               ToolSource.classify("mcp_cursor-browser-extension_browser_type", "cursor")

      assert %{server: "linear", tool: "list_issues", naming: "single_underscore"} =
               ToolSource.classify("mcp_linear_list_issues")
    end

    test "Roo Code spells mcp--<server>--<tool>; Cline names the server in arguments" do
      assert %{server: "github", tool: "create_issue", naming: "roo"} =
               ToolSource.classify("mcp--github--create_issue")

      assert %{kind: "mcp", server: nil, naming: "cline"} = ToolSource.classify("use_mcp_tool")
    end

    test "OpenCode's prefix-free names are read only for OpenCode, outside its built-ins" do
      assert %{kind: "mcp", server: "context7", naming: "inferred"} =
               ToolSource.classify("context7_resolve-library-id", "opencode")

      assert %{kind: "builtin"} = ToolSource.classify("todowrite", "opencode")
      assert %{kind: "function"} = ToolSource.classify("context7_resolve-library-id", "other")
    end

    test "half-qualified names are not MCP" do
      for name <- ["mcp__nothing_after", "mcp____empty", "mcp__", "mcp_", "mcp--x"] do
        refute ToolSource.mcp?(ToolSource.classify(name)), name
      end
    end
  end

  describe "provider-executed MCP" do
    test "an mcp_tool_use or mcp_call block is remote whatever its name says" do
      for block_type <- ToolSource.provider_block_types() do
        assert %{kind: "mcp", server: "deepwiki", origin: "provider", transport: "remote"} =
                 ToolSource.classify("mcp__deepwiki__ask_question", nil, block_type)

        assert %{kind: "mcp", server: nil, origin: "provider"} =
                 ToolSource.classify("ask_question", nil, block_type)
      end
    end
  end

  describe "everything else" do
    test "a coding harness's own tools are built-ins; MCP helpers are set apart" do
      assert %{kind: "builtin", server: nil, origin: nil, transport: nil} =
               ToolSource.classify("Bash", "claude_code")

      assert %{kind: "builtin"} = ToolSource.classify("apply_patch", "codex")
      assert %{kind: "mcp_helper"} = ToolSource.classify("ListMcpResourcesTool", "claude_code")
      assert %{kind: "mcp_helper"} = ToolSource.classify("read_mcp_resource", "codex")
    end

    test "outside a coding harness, unknown tools are the application's functions" do
      assert %{kind: "function"} = ToolSource.classify("lookup_order", "other")
      assert %{kind: "function"} = ToolSource.classify("lookup_order")
      assert %{kind: "builtin"} = ToolSource.classify("Bash", "other")
    end
  end

  test "Codex's hosted web search is a built-in, never an MCP server" do
    assert %{kind: "builtin", server: nil} =
             ToolSource.classify("web_search", "codex", "web_search_call")

    assert %{kind: "builtin"} = ToolSource.classify("web_search", nil, "web_search_call")
  end
end
