defmodule IxwayWeb.SessionShowToolsTest do
  @moduledoc "Skill, MCP, network and tool-call evidence."

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import IxwayWeb.SessionShowFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Execution.Project
  alias Ixway.Observe

  alias Ixway.Observe.{
    MCPUsage,
    NestedToolCall,
    NetworkSpecifics,
    ToolCall,
    ToolCallOutcome,
    ToolCalls
  }

  alias Ixway.Query.Spec
  alias Ixway.Repo
  alias IxwayWeb.{Drill, GridHelpers}

  setup_all do
    %{
      tree_snapshot: Ixway.TreeSnapshot.build(tree: true)
    }
  end

  setup :register_and_log_in_user

  setup do
    on_exit(&Observe.sync/0)
    :ok
  end

  describe "calls that ran under a skill or workflow (ADR-0289)" do
    setup %{tree_snapshot: snapshot} do
      session_id = Ixway.TreeSnapshot.restore(snapshot)
      # The corpus spawns a typed subagent, which derivation attributes; these
      # tests set attribution themselves, so they start from none.
      Repo.update_all(Ixway.Observe.ToolCall,
        set: [
          attributed_kind: nil,
          attributed_name: nil,
          attributed_source: nil,
          attributed_confidence: nil
        ]
      )

      %{session_id: session_id}
    end

    defp attribute!(session_id) do
      Repo.update_all(
        from(t in ToolCall, where: t.session_id == ^session_id and t.tool_name == "Bash"),
        set: [
          attributed_kind: "skill",
          attributed_name: "line-stats",
          attributed_source: "turn",
          attributed_confidence: "medium"
        ]
      )

      Repo.update_all(
        from(t in ToolCall, where: t.session_id == ^session_id and t.tool_name == "Agent"),
        set: [
          invoked_kind: "agent_type",
          invoked_name: "Explore",
          attributed_kind: "agent_type",
          attributed_name: "Explore",
          attributed_source: "self",
          attributed_confidence: "high"
        ]
      )
    end

    test "the column names what each call ran under, and says how in a title", %{
      conn: conn,
      session_id: session_id
    } do
      attribute!(session_id)
      calls = ToolCalls.for_session(session_id)
      [bash, plain | _] = Enum.filter(calls, &(&1.tool_name == "Bash"))
      agent = Enum.find(calls, &(&1.tool_name == "Agent"))

      Repo.update_all(from(t in ToolCall, where: t.id == ^plain.id),
        set: [
          attributed_kind: nil,
          attributed_name: nil,
          attributed_source: nil,
          attributed_confidence: nil
        ]
      )

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      table = "tool-calls"
      grid = GridHelpers.grid_id(view, table)
      refute has_element?(view, "#tool-calls [role=columnheader]", "Ran under")
      Masu.Test.layout(view, grid, hidden: [:source, :repeats])
      set_page_size(view, table, 25)

      assert grid_cell(view, table, bash.id, "ran_under") =~ "line-stats"
      assert grid_cell(view, table, agent.id, "ran_under") =~ "agent"
      assert grid_cell(view, table, plain.id, "ran_under") == "—"

      Masu.Test.sort(view, GridHelpers.grid_id(view, table), {:ran_under, :asc})
      assert grid_sorts(view, table) == [%{"key" => "ran_under", "dir" => "asc"}]

      view |> element(tool_button(bash.id)) |> render_click()
      assert has_element?(view, "#call-detail-#{bash.id}-ran-under", "line-stats")

      assert has_element?(
               view,
               ~s|#call-detail-#{bash.id}-ran-under [title="Followed the line-stats skill in the same turn (medium confidence)"]|
             )

      view |> element(tool_button(agent.id)) |> render_click()

      assert has_element?(
               view,
               ~s|#call-detail-#{agent.id}-ran-under [title="Started the Explore agent (high confidence)"]|
             )
    end

    test "the panel rolls the column up by skill, workflow and agent type", %{
      conn: conn,
      session_id: session_id
    } do
      attribute!(session_id)
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      assert has_element?(view, "#invocations-panel", "Skills and workflows")
      assert has_element?(view, "#invocations .masu-body .masu-row", "line-stats")
      assert has_element?(view, "#invocations .masu-body .masu-row", "Explore")

      # Each row opens its calls in Explore, over this session.
      assert has_element?(
               view,
               ~s(#invocations a[href^="/explore?spec="][href*="line-stats"][href*="#{session_id}"])
             )

      # ...and the spec it carries is one Explore accepts.
      [href] =
        view
        |> element(~s(#invocations .masu-body .masu-row:first-child a[href^="/explore?spec="]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("href")

      %{"spec" => spec} = href |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      assert {:ok, _spec} = Spec.parse(Jason.decode!(spec))

      # Collapsible like its siblings.
      assert has_element?(view, ~s(#invocations-panel button[phx-value-panel="invocations"]))
    end

    test "the panel is absent when nothing ran under anything", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      assert has_element?(view, "#tool-calls")
      refute has_element?(view, "#invocations-panel")
      assert has_element?(view, "#tool-calls [role=gridcell]", "—")
    end
  end

  describe "MCP servers" do
    setup %{tree_snapshot: snapshot} do
      %{session_id: Ixway.TreeSnapshot.restore(snapshot)}
    end

    defp rename_calls!(session_id) do
      [a, b | _] =
        session_id |> ToolCalls.for_session() |> Enum.filter(&(&1.tool_name == "Bash"))

      Repo.update_all(from(t in ToolCall, where: t.id == ^a.id),
        set: [tool_name: "mcp__github__create_issue"]
      )

      Repo.update_all(from(t in ToolCall, where: t.id == ^b.id),
        set: [tool_name: "mcp__claude_ai_Example1__search"]
      )

      Repo.update_all(from(s in Ixway.Observe.Session, where: s.id == ^session_id),
        set: [harness: "claude_code"]
      )

      {a, b}
    end

    # Codex in code mode: one `exec` whose program called MCP tools. The row
    # is named by the program's first call, its server in the tag, and the
    # wire tool stays beside it; replay names the call the same way.
    test "a code-mode program reads as the operation it made, not as exec", %{
      conn: conn,
      session_id: session_id
    } do
      [exec | _] =
        session_id |> ToolCalls.for_session() |> Enum.filter(&(&1.tool_name == "Bash"))

      Repo.update_all(from(t in ToolCall, where: t.id == ^exec.id), set: [tool_name: "exec"])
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
            session_id: session_id,
            agent_id: exec.agent_id,
            ordinal: ordinal,
            tool_name: name,
            inserted_at: now,
            updated_at: now
          }
        end
      )

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      Masu.Test.layout(view, GridHelpers.grid_id(view, "tool-calls"),
        hidden: [:ran_under, :repeats]
      )

      row = view |> element("#tool-calls .masu-body .masu-row", "describe_schema") |> render()
      refute row =~ ~r/>\s*exec\s*</
      assert has_element?(view, "#tool-via-#{exec.id}", "+1 more · via exec")
      assert grid_cell(view, "tool-calls", exec.id, "source") =~ "MCP · ixway_demo"
      assert has_element?(view, "#mcp-servers-panel .masu-body .masu-row", "ixway_demo")

      calls =
        session_id
        |> ToolCalls.for_session()
        |> MCPUsage.annotate("codex")
        |> Enum.find(&(&1.id == exec.id))

      assert MCPUsage.operation_label(calls) == "ixway_demo · describe_schema"
    end

    test "names each server, its origin and honest transport, and splits the calls", %{
      conn: conn,
      session_id: session_id
    } do
      {a, b} = rename_calls!(session_id)
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      assert has_element?(view, "#mcp-servers-panel")
      table = "mcp-servers"
      refute has_element?(view, "##{table} [role=columnheader]", "Transport")
      Masu.Test.layout(view, GridHelpers.grid_id(view, table), hidden: [])
      github = GridHelpers.find_row(view, table, "label", "github")
      assert github["origin"] == "Configured"
      assert github["transport"] == "Unknown"
      assert github["tools"] =~ "create_issue"

      gmail =
        Enum.find(
          Masu.Test.rows(view, GridHelpers.grid_id(view, table)),
          &(&1["label"] =~ "Example")
        )

      assert gmail["origin"] == "Vendor connector"
      assert gmail["transport"] == "Remote"

      assert has_element?(view, "#mcp-split", "2 MCP calls")
      assert has_element?(view, "#mcp-split", "built-in")

      # A server's row opens its calls, each linking to the call's detail.
      view
      |> element("#mcp-servers button[data-row-link]", "github")
      |> render_click()

      assert has_element?(view, "#mcp-inspector", "github")
      assert has_element?(view, "#mcp-inspector-calls-#{a.id}", "create_issue")
      assert has_element?(view, ~s(#mcp-inspector-calls-#{a.id} a[href*="call=#{a.id}"]))
      refute has_element?(view, "#mcp-inspector-calls-#{b.id}")

      # The calls table marks MCP calls with the bare tool name and a badge,
      # and built-ins with a quiet one.
      Masu.Test.layout(view, GridHelpers.grid_id(view, "tool-calls"),
        hidden: [:ran_under, :repeats]
      )

      set_page_size(view, "tool-calls", 25)
      assert grid_cell(view, "tool-calls", a.id, "source") =~ "MCP · github"
      assert grid_cell(view, "tool-calls", b.id, "source") =~ "MCP ·"
      assert render(element(view, tool_button(a.id))) =~ "create_issue"

      other =
        session_id
        |> ToolCalls.for_session()
        |> Enum.find(&(&1.tool_name == "Agent"))

      assert grid_cell(view, "tool-calls", other.id, "source") =~ "built-in"
    end

    test "is absent when the session called no MCP server", %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      refute has_element?(view, "#mcp-servers-panel")
      assert has_element?(view, "#tool-calls")
    end
  end

  describe "Network" do
    setup %{tree_snapshot: snapshot} do
      %{session_id: Ixway.TreeSnapshot.restore(snapshot)}
    end

    test "lists each destination with its category, program and executor", %{
      conn: conn,
      session_id: session_id
    } do
      [a, b | _] =
        session_id |> ToolCalls.for_session() |> Enum.filter(&(&1.tool_name == "Bash"))

      for {call, target} <- [
            {a,
             %{
               "category" => "remote_shell",
               "host" => "prod.example.com",
               "port" => 2222,
               "via" => "ssh",
               "executed_by" => "agent",
               "confidence" => "parsed",
               "scheme" => "ssh"
             }},
            {b,
             %{
               "category" => "web_search",
               "host" => nil,
               "port" => nil,
               "via" => "WebSearch",
               "executed_by" => "provider",
               "confidence" => "exact",
               "scheme" => nil
             }}
          ] do
        hash = Repo.one!(from(t in ToolCall, where: t.id == ^call.id, select: t.use_block_hash))

        Repo.update_all(from(c in Ixway.Observe.ContentBlock, where: c.hash == ^hash),
          set: [tool_network: %{"v" => 1, "targets" => [target]}]
        )
      end

      # The search's retained arguments: what the drilldown reads as "asked for".
      search_hash =
        Repo.one!(from(t in ToolCall, where: t.id == ^b.id, select: t.use_block_hash))

      Repo.update_all(from(c in Ixway.Observe.ContentBlock, where: c.hash == ^search_hash),
        set: [
          content:
            Jason.encode!(%{
              "type" => "tool_use",
              "name" => "WebSearch",
              "input" => %{"query" => "beam gateway latency", "allowed_domains" => ["hexdocs.pm"]}
            }),
          content_omitted: false,
          content_forgotten_at: nil
        ]
      )

      # Read only through the session that owns the call.
      assert %{query: "beam gateway latency"} =
               NetworkSpecifics.for_calls(session_id, [b.id])[b.id]

      assert NetworkSpecifics.for_calls(Ecto.UUID.generate(), [b.id]) == %{}

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      assert has_element?(view, "#network-panel")

      ssh =
        view
        |> element("#network-destinations .masu-body .masu-row", "prod.example.com:2222")
        |> render()

      assert ssh =~ "Remote shell"
      refute ssh =~ "Agent machine"
      refute has_element?(view, "#network-destinations [role=columnheader]", "Executed by")
      assert ssh =~ "Public"

      search =
        view
        |> element("#network-destinations .masu-body .masu-row", "run by the provider")
        |> render()

      assert search =~ "Web search"
      refute has_element?(view, "#network-destinations [role=columnheader]", "Errors")

      assert has_element?(view, "#network-split", "2 of")

      # A row opens its calls beneath the table: the address's shape, who
      # connected, how it was read, and each call linking to its detail.
      refute has_element?(view, "#network-inspector")

      view
      |> element("#network-destinations button[data-row-link]", "prod.example.com:2222")
      |> render_click()

      assert has_element?(view, "#network-inspector-address", "ssh · port 2222 · Public")
      assert has_element?(view, "#network-inspector-executor", "Agent machine")
      assert has_element?(view, "#network-inspector-confidence", "parsed from a shell command")
      assert has_element?(view, "#network-inspector-calls-#{a.id}")
      refute has_element?(view, "#network-inspector-calls-#{b.id}")

      assert has_element?(
               view,
               ~s(#network-inspector-calls-#{a.id} a[href*="call=#{a.id}"])
             )

      # A shell call's command is never read, so the drawer says why there
      # is no URL rather than leaving a column of dashes.
      assert has_element?(view, "#network-inspector-calls-not-retained")
      refute has_element?(view, "#network-inspector-calls-#{a.id}-asked")

      view |> element("#network-inspector-close") |> render_click()
      refute has_element?(view, "#network-inspector")

      # Escape closes it too.
      view
      |> element("#network-destinations button[data-row-link]", "prod.example.com:2222")
      |> render_click()

      view |> element("#network-inspector") |> render_keydown(%{"key" => "Escape"})
      refute has_element?(view, "#network-inspector")

      # A search's row says what it searched for, from the retained arguments.
      view
      |> element("#network-destinations button[data-row-link]", "run by the provider")
      |> render_click()

      asked = "#network-inspector-calls-#{b.id}-asked"
      assert has_element?(view, asked, "beam gateway latency")
      assert has_element?(view, asked, "only hexdocs.pm")

      # The call's own detail says the same, whether linked to or opened in
      # the table; a shell call's command is not read for it.
      {:ok, linked, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree&call=#{b.id}")
      assert has_element?(linked, "#call-detail-#{b.id}-asked-for", "beam gateway latency")

      view |> element(tool_button(a.id)) |> render_click()
      assert has_element?(view, "#call-detail-#{a.id}")
      refute has_element?(view, "#call-detail-#{a.id}-asked-for")
    end

    test "is absent when no call named a destination", %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      refute has_element?(view, "#network-panel")
      assert has_element?(view, "#tool-calls")
    end
  end

  describe "the tool-call panel" do
    setup %{tree_snapshot: snapshot} do
      %{session_id: Ixway.TreeSnapshot.restore(snapshot)}
    end

    test "the evidence precedes the aggregates on every tab", %{
      conn: conn,
      session_id: session_id
    } do
      pos = fn html, needle ->
        {at, _len} = :binary.match(html, needle)
        at
      end

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")
      html = render(view)
      assert pos.(html, ~s(id="tool-calls-panel")) > pos.(html, ~s(id="session-path"))
      assert pos.(html, ~s(id="tool-calls-panel")) < pos.(html, ~s(id="session-requests"))
      assert pos.(html, ~s(id="session-requests")) < pos.(html, "Slowest requests")
      assert pos.(html, ~s(id="session-composition-panel")) < pos.(html, "Slowest requests")
      assert has_element?(view, "#toggle-slowest[aria-expanded='false']")

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")
      html = render(view)
      assert pos.(html, ~s(id="tool-calls-panel")) < pos.(html, ~s(id="session-requests"))
      assert pos.(html, ~s(id="tool-calls-panel")) < pos.(html, "Largest frames")
      assert pos.(html, ~s(id="unplaced-attribution")) < pos.(html, "Largest frames")
      assert has_element?(view, "#toggle-largest[aria-expanded='false']")
    end

    test "for_session carries the argument digest, and Path lists the exact calls with a repeat badge",
         %{conn: conn, session_id: session_id} do
      digest = :crypto.hash(:sha256, "same-args")

      Repo.update_all(
        from(t in ToolCall, where: t.session_id == ^session_id and t.tool_name == "Bash"),
        set: [input_sha256: digest]
      )

      calls = ToolCalls.for_session(session_id)
      bashes = Enum.filter(calls, &(&1.tool_name == "Bash"))
      n = length(bashes)
      assert n > 1
      assert Enum.all?(bashes, &(&1.input_sha256 == Base.encode16(digest, case: :lower)))
      assert Enum.all?(bashes, &(&1.repeats == n))
      refute Enum.any?(calls, &Map.has_key?(&1, :use_block_hash))

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      issued = Enum.find(bashes, & &1.turn_id)
      assert issued

      assert has_element?(view, "#turn-calls-#{issued.turn_id}", "Bash")
      assert has_element?(view, "#turn-calls-#{issued.turn_id}-#{issued.id}-repeats", "×#{n}")

      assert has_element?(
               view,
               ~s(#turn-calls-#{issued.turn_id}-#{issued.id} a[href*="call=#{issued.id}"]),
               "Bash"
             )

      # The optional column and the filter both use the same repeat count.
      refute has_element?(view, "#tool-calls [role=columnheader]", "Repeats")

      Masu.Test.layout(view, GridHelpers.grid_id(view, "tool-calls"),
        hidden: [:source, :ran_under]
      )

      assert grid_cell(view, "tool-calls", issued.id, "repeats") == "×#{n}"
      view |> element("#toggle-repeated-only") |> render_click()
      assert has_element?(view, grid_row("tool-calls", issued.id))
      refute has_element?(view, "#tool-calls [role=gridcell] button", "Agent")
    end

    defp retain_input!(call, input) do
      hash = Repo.one!(from t in ToolCall, where: t.id == ^call.id, select: t.use_block_hash)

      body =
        Jason.encode!(%{"type" => "tool_use", "id" => "x", "name" => "Bash", "input" => input})

      Repo.update_all(from(c in Ixway.Observe.ContentBlock, where: c.hash == ^hash),
        set: [content: body, content_omitted: false, content_forgotten_at: nil]
      )
    end

    test "Show input loads the bounded arguments on demand, and says when they are not retained",
         %{conn: conn, session_id: session_id} do
      calls = ToolCalls.for_session(session_id)
      [retained, gone | _] = Enum.filter(calls, &(&1.tool_name == "Bash" and &1.turn_id))

      retain_input!(retained, %{
        "command" => "mix test --only flaky",
        "zzzzzzzzzzzzzzzzzzzz_pad" => String.duplicate("x", 6000)
      })

      hash = Repo.one!(from t in ToolCall, where: t.id == ^gone.id, select: t.use_block_hash)

      Repo.update_all(from(c in Ixway.Observe.ContentBlock, where: c.hash == ^hash),
        set: [content: nil]
      )

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")
      row = "#turn-calls-#{retained.turn_id}-#{retained.id}"

      refute has_element?(view, "#{row}-input")
      refute render(view) =~ "mix test --only flaky"

      view |> element("#{row}-input-toggle") |> render_click()
      assert has_element?(view, "#{row}-input pre", "mix test --only flaky")
      assert has_element?(view, "#{row}-input", "Input truncated")

      view |> element("#{row}-input-toggle") |> render_click()
      refute has_element?(view, "#{row}-input")

      gone_row = "#turn-calls-#{gone.turn_id}-#{gone.id}"
      view |> element("#{gone_row}-input-toggle") |> render_click()
      assert has_element?(view, "#{gone_row}-input", "Input not retained")
    end

    test "a call of another session yields no input", %{session_id: session_id} do
      [call | _] = Enum.filter(ToolCalls.for_session(session_id), &(&1.tool_name == "Bash"))
      retain_input!(call, %{"command" => "secret"})

      assert %{text: text} = ToolCalls.input_excerpt(session_id, call.id)
      assert text =~ "secret"
      assert ToolCalls.input_excerpt(Ecto.UUID.generate(), call.id) == nil
      assert ToolCalls.input_excerpt(session_id, "not-a-uuid") == nil
    end

    test "a metadata-only viewer cannot load arguments", %{conn: conn} do
      person = Ixway.MyUsageFixtures.person(Ixway.MyUsageFixtures.project())
      {:ok, view, html} = live(log_in_user(conn, person.user), ~p"/sessions/#{person.session_id}")

      refute html =~ "Show input"
      render_hook(view, "toggle_call_input", %{"id" => Ecto.UUID.generate()})
      refute Map.has_key?(assigns(view), :call_inputs)
      refute render(view) =~ "Input not retained"
    end

    test "lists the thread's calls, with the spawn edge visible", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      assert has_element?(view, "#tool-calls")

      # The tool name is the way into *this call's* detail now; the tool's
      # own overview is the secondary link inside it (ADR-0064 keeps both).
      bash =
        session_id
        |> ToolCalls.for_session()
        |> Enum.find(&(&1.tool_name == "Bash"))

      assert bash
      view |> element(tool_button(bash.id)) |> render_click()

      # The drill covers this session's own span, never all of history, and
      # keeps the session it came from.
      assert has_element?(
               view,
               ~s(#call-detail-#{bash.id}-all-calls a[href^="/agents/composition?tool=Bash"][href*="session=#{session_id}"][href*="from="])
             )

      refute has_element?(
               view,
               ~s(#call-detail-#{bash.id}-all-calls a[href*="window=all"])
             )

      # The Agent call's inspector still links the subagent's lane.
      agent = Enum.find(ToolCalls.for_session(session_id), &(&1.tool_name == "Agent"))
      set_page_size(view, "tool-calls", 25)
      view |> element(tool_button(agent.id)) |> render_click()
      assert has_element?(view, "#call-detail-#{agent.id}-subagent", "subagent")

      # Only a failure is a badge; success stays a quiet dash, named on
      # hover. Nothing in this corpus errored.
      assert has_element?(view, ~s(#tool-calls span[title="Succeeded"]))
      refute has_element?(view, "#tool-calls .badge", "ok")
      refute has_element?(view, "#tool-calls .badge-error")
    end

    test "the call detail shows a harness report beside the wire's outcome (ADR-0286)",
         %{conn: conn, session_id: session_id} do
      bash = session_id |> ToolCalls.for_session() |> Enum.find(&(&1.tool_name == "Bash"))

      Repo.update_all(from(t in ToolCall, where: t.id == ^bash.id),
        set: [is_error: false, reported_error: true]
      )

      Repo.insert!(%ToolCallOutcome{
        id: Ecto.UUID.generate(),
        project_id: Project.default_id(),
        event_key: :crypto.strong_rand_bytes(32),
        call_id: bash.tool_use_id,
        tool_name: "Bash",
        exit_code: 2,
        success: true,
        duration_ms: 1_250,
        output_truncated: true,
        parent_call_id: "",
        tool_call_id: bash.id
      })

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")
      view |> element(tool_button(bash.id)) |> render_click()

      assert has_element?(
               view,
               "#call-detail-#{bash.id}-reported",
               "exit 2 · 1.3s · output truncated"
             )

      # The wire said it succeeded, so that stands; the disagreement is shown.
      assert has_element?(view, "#call-detail-#{bash.id}-status", "Succeeded")

      assert has_element?(
               view,
               "#call-detail-#{bash.id}-disagreement",
               "telemetry disagrees"
             )
    end

    test "a result whose outcome the harness did not state reads unknown, not ok (ADR-0285)",
         %{conn: conn, session_id: session_id} do
      bash = session_id |> ToolCalls.for_session() |> Enum.find(&(&1.tool_name == "Bash"))
      Repo.update_all(from(t in ToolCall, where: t.id == ^bash.id), set: [is_error: nil])

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      unstated = ~s(#{grid_row("tool-calls", bash.id)} span[title^="A result came back"])
      assert has_element?(view, unstated)
      refute has_element?(view, ~s(#{grid_row("tool-calls", bash.id)} span[title="Succeeded"]))

      view |> element(tool_button(bash.id)) |> render_click()

      assert has_element?(
               view,
               "#call-detail-#{bash.id}-status",
               "the harness did not say whether the call succeeded"
             )

      refute has_element?(view, "#call-detail-#{bash.id}-status", "Succeeded")

      assert has_element?(view, "#call-detail-#{bash.id}-when", "Issue time unavailable")
      assert has_element?(view, "#call-detail-#{bash.id}-requests", "No request linked")

      # TreeCorpus seeds no output-side walks, so no call has a producer to
      # date its round trip from — every round-trip cell must say so rather
      # than say zero.
      round_trips =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#tool-calls .masu-body [role=gridcell]:nth-child(4)")
        |> LazyHTML.text()

      assert round_trips != ""
      refute round_trips =~ ~r/\d/
    end

    test "a call's own detail opens in place, and says everything the row knows", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      call =
        session_id
        |> ToolCalls.for_session()
        |> Enum.find(&(&1.tool_name == "Agent"))

      assert call

      # Closed by default: a table of a hundred calls is a table, not a
      # hundred open panels.
      refute has_element?(view, "#call-detail-#{call.id}")

      view |> element(tool_button(call.id)) |> render_click()

      assert has_element?(view, "#call-detail-#{call.id}")

      # The issuing-turn link targets the timeline row.
      assert has_element?(
               view,
               ~s(#call-detail-#{call.id}-turn a[href="#{Drill.to({:session, session_id, turn: call.turn_id}, %{via: :sessions})}"]),
               String.slice(call.turn_id, 0, 8)
             )

      # What went in and what came back, side by side.
      assert has_element?(view, "#call-detail-#{call.id}-sizes")

      # The spawn edge as a way *into* the subagent's work, not as a fact
      # about a UUID.
      assert call.spawned_agent_id
      assert has_element?(view, "#call-detail-#{call.id}-subagent a")

      # The verification anchors, in hex — a list since ADR-0113, because a
      # spawn call can brief more than one child.
      assert [hash | _rest] = call.prompt_sha256s

      assert render(element(view, "#call-detail-#{call.id}-prompt-hash")) =~
               String.slice(hash, 0, 12)

      # The request that carried the result back.
      assert call.result_request_id

      assert has_element?(
               view,
               ~s(#call-detail-#{call.id}-requests a[href="#{Drill.to({:request, call.result_request_id}, %{via: :sessions})}"]),
               String.slice(call.result_request_id, 0, 8)
             )

      # The composition overview stays reachable, as the *secondary* link.
      assert has_element?(
               view,
               ~s(#call-detail-#{call.id}-all-calls a[href^="/agents/composition?tool=Agent"][href*="session=#{session_id}"])
             )
    end

    test "?call= lands with that call's detail open and its page paged to", %{
      conn: conn,
      session_id: session_id
    } do
      calls = ToolCalls.for_session(session_id)
      call = List.last(calls)

      {:ok, view, _html} =
        live(conn, Drill.to({:session, session_id, call: call.id}) |> String.replace(~r/#.*/, ""))

      assert has_element?(view, "#tool-call-#{call.id}")
      assert has_element?(view, "#call-detail-#{call.id}")
      assert has_element?(view, grid_row("tool-calls", call.id))
      assert has_element?(view, "#tool-call-#{call.id}-title[tabindex='-1']")
    end

    test "it folds like the other panels", %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      view |> element("#toggle-tools") |> render_click()
      assert has_element?(view, "#toggle-tools[aria-expanded='false']")
      assert has_element?(view, ".hidden #tool-calls")
    end
  end

  defp tool_button(id), do: "#tool-calls-row-#{id} button[data-row-link]"
end
