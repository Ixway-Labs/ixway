defmodule Ixway.Observe.MCPUsageTest do
  @moduledoc """
  MCP usage is read from the corpus's real tool calls, renamed to the MCP
  spellings harnesses use: the read model must place, classify and count
  them without double counting a session that called several tools.
  """

  use Ixway.DataCase, async: true, group: :corpus

  alias Ixway.Execution.Project

  alias Ixway.Observe.{
    ContentBlock,
    MCPUsage,
    NestedToolCall,
    Session,
    TokenAttribution,
    ToolCall,
    ToolCallOutcome
  }

  alias Ixway.Org.Mapping
  alias Ixway.Query.Filter
  alias Ixway.TreeCorpus

  @mapping Mapping.global([], [], [], [], %{})

  setup do
    TreeCorpus.seed_and_derive()

    calls =
      Repo.all(
        from t in ToolCall,
          where: t.tool_name == "Bash",
          order_by: [t.inserted_at, t.id]
      )

    # Two calls to one GitHub tool, one to another, one to a claude.ai connector.
    [a, b, c, d] = Enum.take(calls, 4)
    rename(a, "mcp__github__create_issue")
    rename(b, "mcp__github__create_issue")
    rename(c, "mcp__github__list_prs")
    rename(d, "mcp__claude_ai_Gmail__search")
    Repo.update_all(from(t in ToolCall, where: t.id == ^a.id), set: [is_error: true])

    Repo.update_all(from(s in Session, where: s.id == ^a.session_id),
      set: [harness: "claude_code"]
    )

    %{session_id: a.session_id}
  end

  defp rename(call, name),
    do: Repo.update_all(from(t in ToolCall, where: t.id == ^call.id), set: [tool_name: name])

  defp report(opts \\ []) do
    filter = Filter.new(:requests) |> Map.put(:time_range, %{window: :all, from: nil, to: nil})
    MCPUsage.report(filter, Keyword.merge([mapping: @mapping, definitions: []], opts))
  end

  test "servers fold their tools, with distinct sessions and the error rate" do
    %{servers: servers, totals: totals} = report()

    github = Enum.find(servers, &(&1.server == "github"))
    assert github.calls == 3
    assert github.errors == 1
    assert github.sessions == 1
    assert github.transport == "unknown"
    assert github.origin == "configured"
    assert github.harnesses == ["claude_code"]
    assert [%{tool: "create_issue", calls: 2}, %{tool: "list_prs", calls: 1}] = github.tools

    gmail = Enum.find(servers, &(&1.server == "claude_ai_Gmail"))
    assert %{label: "claude.ai Gmail", transport: "remote", origin: "connector", calls: 1} = gmail

    assert totals.servers == 2
    assert totals.mcp_calls == 4
    assert totals.sessions == 1
    assert totals.remote == 1
    assert totals.unknown_transport == 1
  end

  test "the split sets MCP calls apart from the harness's built-ins" do
    %{split: split, totals: totals} = report()
    by_kind = Map.new(split, &{&1.kind, &1})

    assert by_kind["mcp"].calls == 4
    assert by_kind["mcp"].by_harness == %{"claude_code" => 4}
    assert by_kind["builtin"].calls > 0
    assert totals.tool_calls == split |> Enum.map(& &1.calls) |> Enum.sum()
  end

  test "an offered server nobody called is listed with its definition cost" do
    definitions = [
      %{name: "mcp__github__create_issue", tokens: 120, exact_tokens: 120},
      %{name: "mcp__sentry__get_issue", tokens: 300, exact_tokens: 0},
      %{name: "Bash", tokens: 900, exact_tokens: 900}
    ]

    %{servers: servers, totals: totals} = report(definitions: definitions)

    sentry = Enum.find(servers, &(&1.server == "sentry"))
    assert %{calls: 0, definition_tokens: 300, tools_offered: 1, tools_called: 0} = sentry

    github = Enum.find(servers, &(&1.server == "github"))
    assert github.definition_tokens == 120
    assert %{tool: "create_issue", offered?: true} = hd(github.tools)
    assert %{tool: "list_prs", offered?: false} = List.last(github.tools)

    assert totals.definition_tokens == 420
  end

  test "a window that excludes every carrying request reads nothing" do
    filter =
      Filter.new(:requests)
      |> Map.put(:time_range, %{
        window: nil,
        from: ~U[2000-01-01 00:00:00Z],
        to: ~U[2000-01-02 00:00:00Z]
      })

    assert %{servers: [], totals: %{mcp_calls: 0, tool_calls: 0}} =
             MCPUsage.report(filter, mapping: @mapping, definitions: [])
  end

  test "a session's report needs no window", %{session_id: session_id} do
    %{servers: servers, split: split} = MCPUsage.session(session_id)

    assert Enum.map(servers, & &1.server) |> Enum.sort() == ["claude_ai_Gmail", "github"]
    assert Enum.find(split, &(&1.kind == "mcp")).calls == 4

    # Each server's calls, as many as its row counts.
    %{calls: calls} = MCPUsage.session(session_id)

    for server <- servers do
      refs = Map.fetch!(calls, server.key)
      assert length(refs) == server.calls
      assert Enum.all?(refs, &(is_binary(&1.call_id) and &1.nested? == false))
    end
  end

  test "a call seen only by its result is left out of a session's report",
       %{session_id: session_id} do
    # The shape that 500'd a real Codex session: a result whose use half
    # was never in a thread leaves a row with no name to classify.
    before = MCPUsage.session(session_id)
    Repo.update_all(from(s in Session, where: s.id == ^session_id), set: [harness: "codex"])
    now = DateTime.utc_now()

    agent_id =
      Repo.one!(
        from t in ToolCall, where: t.session_id == ^session_id, limit: 1, select: t.agent_id
      )

    Repo.insert_all(ToolCall, [
      %{
        id: Ecto.UUID.generate(),
        session_id: session_id,
        agent_id: agent_id,
        tool_use_id: "call_result_only",
        result_block_hash: :crypto.hash(:sha256, "result-only"),
        inserted_at: now,
        updated_at: now
      }
    ])

    %{split: split} = MCPUsage.session(session_id)
    count = fn rows -> rows |> Enum.map(& &1.calls) |> Enum.sum() end
    assert count.(split) == count.(before.split)
  end

  describe "one server" do
    defp server(key, opts \\ []) do
      filter = Filter.new(:requests) |> Map.put(:time_range, %{window: :all, from: nil, to: nil})
      MCPUsage.server(filter, key, Keyword.merge([mapping: @mapping, definitions: []], opts))
    end

    test "carries the report's row, its sessions and who called it" do
      detail = server("github")

      assert %{server: "github", calls: 3, definitions: "on_demand"} = detail.server
      assert detail.server.names == ["mcp__github__create_issue", "mcp__github__list_prs"]
      assert detail.server.first_at && detail.server.last_at

      # Nobody is mapped, so every call is unattributed.
      assert [%{id: nil, calls: 3, errors: 1, sessions: 1}] = detail.people

      assert [%{calls: 3, harness: "claude_code", tools: ["create_issue", "list_prs"]}] =
               detail.sessions

      assert detail.endpoints == []
    end

    test "a sent definition makes the server's definitions sent" do
      definitions = [%{name: "mcp__github__create_issue", tokens: 120, exact_tokens: 120}]

      assert %{definitions: "sent", definition_tokens: 120} =
               server("github", definitions: definitions).server
    end

    test "a server nothing in scope names is nil" do
      assert server("no_such_server") == nil
    end

    test "hosts its own tools were sent to, once per block and tool" do
      call =
        Repo.one!(
          from t in ToolCall,
            where: t.tool_name == "mcp__github__list_prs",
            limit: 1
        )

      rename(call, "mcp__playwright__browser_navigate")

      targets = [
        %{
          "host" => "example.com",
          "category" => "browser",
          "executed_by" => "mcp_server",
          "confidence" => "exact",
          "via" => "browser_navigate"
        },
        # The agent's own connection is not the server's.
        %{
          "host" => "agent.example",
          "category" => "http",
          "executed_by" => "agent",
          "confidence" => "parsed",
          "via" => "Bash"
        }
      ]

      Repo.update_all(from(b in ContentBlock, where: b.hash == ^call.use_block_hash),
        set: [tool_network: %{"v" => 1, "targets" => targets}]
      )

      assert [%{host: "example.com", tool: "browser_navigate", calls: 1}] =
               server("playwright").endpoints
    end
  end

  describe "code-mode programs" do
    # Codex in code mode sends one `exec` whose program calls MCP tools
    # (ADR-0285). The program's calls are the operations: counted at the wire,
    # every one read as the built-in `exec` and no server appeared.
    setup %{session_id: session_id} do
      exec =
        Repo.one!(
          from t in ToolCall,
            where: t.session_id == ^session_id and t.tool_name != "Bash",
            where: not like(t.tool_name, "mcp%"),
            order_by: [t.inserted_at, t.id],
            limit: 1
        )

      rename(exec, "exec")
      now = DateTime.utc_now()

      Repo.insert_all(
        NestedToolCall,
        for {name, ordinal} <- [
              {"mcp__ixway_demo__describe_schema", 0},
              {"mcp__ixway_demo__query", 1}
            ] do
          %{
            id: Ecto.UUID.generate(),
            tool_call_id: exec.id,
            session_id: exec.session_id,
            agent_id: exec.agent_id,
            ordinal: ordinal,
            tool_name: name,
            inserted_at: now,
            updated_at: now
          }
        end
      )

      %{exec: exec}
    end

    test "a program's MCP calls count for their server, and the program does not" do
      %{servers: servers, split: split} = report()

      demo = Enum.find(servers, &(&1.server == "ixway_demo"))
      assert %{calls: 2, sessions: 1, harnesses: ["claude_code"]} = demo
      assert demo.tools |> Enum.map(& &1.tool) |> Enum.sort() == ["describe_schema", "query"]

      # 4 renamed wire calls plus 2 program calls.
      by_kind = Map.new(split, &{&1.kind, &1.calls})
      assert by_kind["mcp"] == 6

      # Without its program's calls the same exec is one built-in call again,
      # so with them it was counted in neither MCP nor built-in.
      Repo.delete_all(NestedToolCall)
      without = Map.new(report().split, &{&1.kind, &1.calls})
      assert without["mcp"] == 4
      assert without["builtin"] == Map.get(by_kind, "builtin", 0) + 1
    end

    test "the session read and the call annotation both reach the program's servers", %{
      session_id: session_id,
      exec: exec
    } do
      assert "ixway_demo" in Enum.map(MCPUsage.session(session_id).servers, & &1.server)

      [annotated] =
        MCPUsage.annotate(
          [%{id: exec.id, tool_name: "exec", nested: nested(exec)}],
          "codex"
        )

      assert annotated.source.kind == "builtin"
      assert annotated.program_servers == ["ixway_demo"]
      assert Enum.all?(annotated.nested, &(&1.tool_source.server == "ixway_demo"))
      # The outcome source a nested row already carries is left alone.
      assert Enum.all?(annotated.nested, &(&1.source == "printed"))
    end

    test "the server's page splits the program's one result evenly", %{exec: exec} do
      filter = Filter.new(:requests) |> Map.put(:time_range, %{window: :all, from: nil, to: nil})
      detail = MCPUsage.server(filter, "ixway_demo", mapping: @mapping, definitions: [])

      assert detail.server.definitions == "on_demand"

      carried =
        Repo.one(
          from a in TokenAttribution,
            where: a.block_hash == ^exec.result_block_hash and is_nil(a.superseded_by),
            select: coalesce(sum(a.tokens), 0)
        )

      %{"describe_schema" => schema, "query" => query} = detail.results
      assert schema == query
      assert_in_delta schema.carried_tokens + query.carried_tokens, carried, 1
      assert schema.result_tokens <= schema.carried_tokens
    end

    test "the server's page lists the transport Codex reported for its calls", %{exec: exec} do
      [schema, query] = nested(exec)
      outcome(nested_tool_call_id: schema.id, mcp_server_origin: "http://127.0.0.1:4000")
      outcome(nested_tool_call_id: query.id, mcp_server_origin: "http://127.0.0.1:4000")
      # A report with no origin, and one matched to no call, add nothing.
      outcome(nested_tool_call_id: query.id, mcp_server_origin: nil)
      outcome(mcp_server_origin: "https://elsewhere.example")

      filter = Filter.new(:requests) |> Map.put(:time_range, %{window: :all, from: nil, to: nil})
      detail = MCPUsage.server(filter, "ixway_demo", mapping: @mapping, definitions: [])

      # Telemetry covered both calls, so the names infer nothing beside it.
      assert [
               %{
                 source: "client_reported",
                 origin: "http://127.0.0.1:4000",
                 transport: "url",
                 scope: "loopback",
                 calls: 2,
                 last_at: %DateTime{}
               }
             ] = detail.connections

      assert [%{source: "name_inferred", transport: "unknown", origin: nil, scope: nil}] =
               MCPUsage.server(filter, "github", mapping: @mapping, definitions: []).connections
    end

    defp outcome(fields) do
      Repo.insert!(
        struct!(
          %ToolCallOutcome{
            id: Ecto.UUID.generate(),
            project_id: Project.default_id(),
            event_key: :crypto.strong_rand_bytes(32),
            call_id: "exec-" <> Ecto.UUID.generate(),
            tool_name: "mcp__ixway_demo__query",
            mcp: true,
            mcp_server: "ixway_demo",
            success: true
          },
          fields
        )
      )
    end

    defp nested(exec) do
      Repo.all(
        from n in NestedToolCall,
          where: n.tool_call_id == ^exec.id,
          order_by: n.ordinal,
          select: %{id: n.id, tool_name: n.tool_name, source: "printed"}
      )
    end
  end

  describe "servers declared to a provider (ADR-0296)" do
    setup do
      # One more call, run by Anthropic's MCP connector for a server the
      # client also calls `github` locally.
      provider_call =
        Repo.one!(
          from t in ToolCall,
            where: not like(t.tool_name, "mcp%") and not is_nil(t.use_block_hash),
            order_by: [t.inserted_at, t.id],
            limit: 1
        )

      rename(provider_call, "mcp__github__search_code")

      Repo.update_all(from(b in ContentBlock, where: b.hash == ^provider_call.use_block_hash),
        set: [block_type: "mcp_tool_use"]
      )

      request_id = carrying_request(provider_call)
      other_request = other_request(request_id)

      declare(request_id, %{label: "github", origin: "https://api.githubcopilot.com"})
      # Declared on another request and never called.
      declare(other_request, %{label: "linear", origin: "https://mcp.linear.app", ordinal: 0})

      declare(other_request, %{
        label: "intranet",
        origin: "http://10.0.0.5:8080",
        auth_mode: "none",
        ordinal: 1
      })

      %{request_id: request_id, provider_session: provider_call.session_id}
    end

    test "a provider-reached server does not merge with a client one sharing its label" do
      %{servers: servers, totals: totals} = report()
      github = Enum.filter(servers, &(&1.label == "github"))

      assert [client] = Enum.filter(github, &(&1.reach == "client"))
      assert [provider] = Enum.filter(github, &(&1.reach == "provider"))

      assert %{key: "github", calls: 3, origin: "configured", transport: "unknown"} = client

      assert %{provider: "anthropic", origin: "provider", transport: "remote", calls: 1} =
               provider

      assert "~anthropic-" <> _digest = provider.key
      assert provider.declared_requests == 1
      assert [%{tool: "search_code", calls: 1}] = provider.tools

      assert [
               %{
                 source: "provider_declared",
                 provider: "anthropic",
                 origin: "https://api.githubcopilot.com",
                 transport: "url",
                 auth_mode: "token",
                 scope: "public",
                 calls: 1,
                 requests: 1
               }
             ] = provider.connections

      assert totals.declared == 3
      assert totals.mcp_calls == 5
    end

    test "a server declared but never called has a row that claims no contact" do
      %{servers: servers} = report()

      linear = Enum.find(servers, &(&1.label == "linear"))
      assert %{calls: 0, declared_requests: 1, reach: "provider", tools: []} = linear
      assert [%{source: "provider_declared", calls: 0, scope: "public"}] = linear.connections

      intranet = Enum.find(servers, &(&1.label == "intranet"))
      assert [%{scope: "private", auth_mode: "none"}] = intranet.connections
    end

    test "private traffic's declarations are read like any other" do
      assert {keys, _} = Repo.update_all(Ixway.Gateway.Key, set: [privacy_mode: true])
      assert keys > 0
      %{servers: servers} = report()
      assert %{declared_requests: 1} = Enum.find(servers, &(&1.label == "linear"))
    end

    test "the same origin under another label stays its own row" do
      %{servers: servers} = report()
      keys = servers |> Enum.filter(&(&1.reach == "provider")) |> Enum.map(& &1.key)
      assert length(Enum.uniq(keys)) == 3
    end

    test "the server page opens a provider row by its key, and names the related rows" do
      provider = Enum.find(report().servers, &(&1.label == "github" and &1.reach == "provider"))
      detail = server(provider.key)

      assert detail.server.key == provider.key
      assert detail.server.calls == 1
      assert [%{key: "github", reach: "client"}] = detail.related

      # The old name-only link still opens the client's server, and points on.
      client = server("github")
      assert client.server.calls == 3
      assert [%{key: key, reach: "provider", provider: "anthropic"}] = client.related
      assert key == provider.key
    end

    test "the filter's window and key apply to declarations through their request" do
      empty =
        Filter.new(:requests)
        |> Map.put(:time_range, %{
          window: nil,
          from: ~U[2000-01-01 00:00:00Z],
          to: ~U[2000-01-02 00:00:00Z]
        })

      assert %{servers: []} = MCPUsage.report(empty, mapping: @mapping, definitions: [])

      no_such_key =
        Filter.new(:requests)
        |> Map.put(:time_range, %{window: :all, from: nil, to: nil})
        |> Filter.put({:key, :eq, "no-such-key-#{System.unique_integer([:positive])}"})

      assert %{servers: []} = MCPUsage.report(no_such_key, mapping: @mapping, definitions: [])
    end

    test "a session's provider calls carry the provider row's key", %{provider_session: id} do
      %{servers: servers, calls: calls} = MCPUsage.session(id)
      provider = Enum.find(servers, &(&1.reach == "provider"))
      assert [%{tool: "search_code"}] = Map.fetch!(calls, provider.key)
    end

    defp carrying_request(call) do
      Repo.one!(
        from t in Ixway.Observe.LogicalToolCall,
          join: m in Ixway.Observe.Message,
          on: m.id == coalesce(t.use_message_id, t.result_message_id),
          where: t.id == ^call.id,
          select: type(m.first_request_id, Ecto.UUID)
      )
    end

    defp other_request(request_id) do
      Repo.one!(
        from r in Ixway.Observe.RequestRecord,
          where: r.id != ^request_id,
          order_by: r.requested_at,
          limit: 1,
          select: r.id
      )
    end

    defp declare(request_id, fields) do
      request = Repo.get!(Ixway.Observe.RequestRecord, request_id)

      Repo.insert!(
        struct!(
          %Ixway.Observe.RequestMCPServer{
            gateway_request_id: request.id,
            project_id: request.project_id,
            ordinal: 0,
            provider: "anthropic",
            transport: "url",
            auth_mode: "token",
            requested_at: request.requested_at
          },
          fields
        )
      )
    end
  end
end
