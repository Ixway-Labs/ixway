defmodule Ixway.Efficiency.ToolLoadingTest do
  use Ixway.DataCase, async: false

  alias Ixway.{Access, AccountsFixtures, EfficiencyFixtures, Repo}
  alias Ixway.Efficiency.ToolLoading
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Query.Scope, as: QueryScope

  setup do
    settings = [
      {"query.enabled", true},
      {"query.prose_visible", true},
      {"insights.individual_level", true},
      {"insights.min_group_size", 1},
      {"insights.individual_narratives", true}
    ]

    cached = Map.new(settings, fn {k, _} -> {k, :ets.lookup(SettingsCache.table(), k)} end)

    on_exit(fn ->
      for {key, rows} <- cached do
        :ets.delete(SettingsCache.table(), key)
        Enum.each(rows, &:ets.insert(SettingsCache.table(), &1))
      end
    end)

    for {k, v} <- settings, do: Settings.put(k, v, nil, "tool-loading-test")

    user = AccountsFixtures.user_fixture(%{role: "owner", people_read: true, content_read: true})
    %{caller: Access.scope(user), scope: QueryScope.for_user(user)}
  end

  defp fn_tool(name, extra \\ %{}),
    do: Map.merge(EfficiencyFixtures.tool_definition(name, 300), extra)

  defp tool_search(type \\ "tool_search_tool_regex_20251119"),
    do: %{"type" => type, "name" => "tool_search_tool_regex"}

  defp read_one(scope, f) do
    assert {:ok, results} = ToolLoading.read(scope, f.project.id, f.ids)
    results[hd(f.ids)]
  end

  defp seed(caller, tools, opts \\ []),
    do: EfficiencyFixtures.seed([caller: caller, tools: tools, requests: 1] ++ opts)

  test "pure classification of wire definitions" do
    assert %{state: :eager} = ToolLoading.classify_definition(fn_tool("a"))

    assert %{state: :deferred} =
             ToolLoading.classify_definition(fn_tool("a", %{"defer_loading" => true}))

    assert %{state: :eager} =
             ToolLoading.classify_definition(fn_tool("a", %{"defer_loading" => false}))

    assert %{state: :unknown, reason: :content_malformed} =
             ToolLoading.classify_definition(fn_tool("a", %{"defer_loading" => "yes"}))

    assert %{state: :tool_search_present} = ToolLoading.classify_definition(tool_search())

    assert %{state: :tool_search_present} =
             ToolLoading.classify_definition(%{"type" => "tool_search"})

    toolset = %{"type" => "mcp_toolset", "mcp_server_name" => "s"}
    assert %{state: :eager} = ToolLoading.classify_definition(toolset)

    assert %{state: :deferred, partial: false} =
             ToolLoading.classify_definition(
               Map.put(toolset, "default_config", %{"defer_loading" => true})
             )

    assert %{state: :deferred, partial: true} =
             ToolLoading.classify_definition(
               Map.merge(toolset, %{
                 "default_config" => %{"defer_loading" => true},
                 "configs" => %{"hot" => %{"defer_loading" => false}}
               })
             )

    assert %{state: :deferred, partial: true} =
             ToolLoading.classify_definition(%{
               "type" => "namespace",
               "name" => "crm",
               "tools" => [%{"defer_loading" => true}, %{}]
             })
  end

  test "summary precedence never promotes unknown to eager" do
    eager = ToolLoading.classify_definition(fn_tool("a"))
    unknown = ToolLoading.classify("tool_def", {:unavailable, :content_unavailable})

    assert %{state: :unknown, reason: :content_unavailable, resolved?: false} =
             ToolLoading.summarize([eager, unknown])

    assert %{state: :unknown, reason: :transformed_request} =
             ToolLoading.summarize([eager], :transformed_request)

    assert %{state: :no_tools, resolved?: true} = ToolLoading.summarize([])
  end

  test "a deferred tool is deferred; plain tools stay eager", %{caller: caller, scope: scope} do
    f = seed(caller, [fn_tool("read"), fn_tool("lazy", %{"defer_loading" => true})])
    summary = read_one(scope, f)

    assert %{state: :deferred, resolved?: true, tool_search?: false} = summary
    assert %{total: 2, eager: 1, deferred: 1} = summary.counts
    assert [%{state: :eager, block_type: "tool_def"}, %{state: :deferred}] = summary.tools

    eager = seed(caller, [fn_tool("read"), fn_tool("write")])
    assert %{state: :eager, resolved?: true} = read_one(scope, eager)
  end

  test "a tool-search tool with deferred MCP tools is tool_search_present", %{
    caller: caller,
    scope: scope
  } do
    toolset = %{
      "type" => "mcp_toolset",
      "mcp_server_name" => "docs",
      "default_config" => %{"defer_loading" => true}
    }

    f = seed(caller, [tool_search(), toolset, fn_tool("read")])
    summary = read_one(scope, f)

    assert %{state: :tool_search_present, tool_search?: true, resolved?: false} = summary
    assert %{total: 3, tool_search: 1, deferred: 1, eager: 1} = summary.counts

    assert [%{block_type: "tool_search_tool_regex_20251119"}, %{block_type: "mcp_toolset"}, _] =
             summary.tools
  end

  test "tool search is visible from metadata even when content is omitted", %{
    caller: caller,
    scope: scope
  } do
    f = seed(caller, [tool_search(), fn_tool("read")])
    omit_content()

    summary = read_one(scope, f)
    assert summary.state == :tool_search_present

    assert [%{state: :tool_search_present}, %{state: :unknown, reason: :content_unavailable}] =
             summary.tools
  end

  test "an all-eager MCP toolset is eager", %{caller: caller, scope: scope} do
    toolset = %{"type" => "mcp_toolset", "mcp_server_name" => "docs", "default_config" => %{}}
    f = seed(caller, [toolset, fn_tool("read")])
    assert %{state: :eager, counts: %{eager: 2}} = read_one(scope, f)
  end

  test "omitted or forgotten content is unknown, never eager", %{caller: caller, scope: scope} do
    f = seed(caller, [fn_tool("read"), fn_tool("write")])
    omit_content()
    assert %{state: :unknown, reason: :content_unavailable} = read_one(scope, f)

    g = seed(caller, [fn_tool("other")])

    Repo.query!(
      "UPDATE content_blocks SET content = NULL, content_omitted = false, content_forgotten_at = now() WHERE block_type = 'tool_def'"
    )

    assert %{state: :unknown, reason: :content_unavailable} = read_one(scope, g)
  end

  test "a caller without content authority gets unknown for definitions", %{
    caller: caller,
    scope: scope
  } do
    f = seed(caller, [fn_tool("read")])
    assert %{state: :eager} = read_one(scope, f)

    Settings.put("query.prose_visible", false, nil, "tool-loading-test")
    assert %{state: :unknown, reason: :content_restricted} = read_one(scope, f)
  end

  test "an OpenAI Responses request with flat function tools", %{caller: caller, scope: scope} do
    responses = fn name, extra ->
      Map.merge(
        %{
          "type" => "function",
          "name" => name,
          "parameters" => %{"type" => "object", "properties" => %{}}
        },
        extra
      )
    end

    f =
      seed(
        caller,
        [
          responses.("lookup", %{}),
          responses.("later", %{"defer_loading" => true}),
          %{"type" => "tool_search"}
        ],
        ingress_dialect: "responses"
      )

    summary = read_one(scope, f)
    assert summary.state == :tool_search_present
    assert %{total: 3, eager: 1, deferred: 1, tool_search: 1} = summary.counts

    plain = seed(caller, [responses.("lookup", %{})], ingress_dialect: "responses")
    assert %{state: :eager} = read_one(scope, plain)
  end

  test "translated, shaped or unsupported requests are unknown", %{caller: caller, scope: scope} do
    f = seed(caller, [fn_tool("read")])

    Repo.query!("UPDATE gateway_requests SET egress_path = 'translated' WHERE id = $1", [
      Ecto.UUID.dump!(hd(f.ids))
    ])

    assert %{state: :unknown, reason: :transformed_request} = read_one(scope, f)

    g = seed(caller, [fn_tool("read")])

    Repo.query!("UPDATE gateway_requests SET shape_outcome = 'shaped' WHERE id = $1", [
      Ecto.UUID.dump!(hd(g.ids))
    ])

    assert %{state: :unknown, reason: :transformed_request} = read_one(scope, g)

    h = seed(caller, [fn_tool("read")], ingress_dialect: "gemini")
    assert %{state: :unknown, reason: :unsupported_dialect} = read_one(scope, h)
  end

  test "requests without a tools section and unseen ids", %{caller: caller, scope: scope} do
    f = seed(caller, [])
    assert %{state: :no_tools, resolved?: true} = read_one(scope, f)

    missing = Ecto.UUID.generate()

    assert {:ok, %{^missing => %{state: :unknown, reason: :not_visible}}} =
             ToolLoading.read(scope, f.project.id, [missing])
  end

  test "another caller's scope cannot read the request", %{caller: caller} do
    f = seed(caller, [fn_tool("read")])
    other = QueryScope.for_user(AccountsFixtures.user_fixture(%{role: "member"}))

    assert {:ok, results} = ToolLoading.read(other, f.project.id, f.ids)
    assert %{state: :unknown, reason: :not_visible} = results[hd(f.ids)]
  end

  test "an oversized id list is refused", %{scope: scope} do
    ids = for _ <- 1..501, do: Ecto.UUID.generate()
    assert {:error, :too_many_requests} = ToolLoading.read(scope, Ecto.UUID.generate(), ids)
  end

  defp omit_content do
    Repo.query!(
      "UPDATE content_blocks SET content = NULL, content_omitted = true WHERE section = 'tools'"
    )
  end
end
