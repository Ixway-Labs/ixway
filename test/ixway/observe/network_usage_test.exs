defmodule Ixway.Observe.NetworkUsageTest do
  @moduledoc """
  Network usage is read from the corpus's real tool calls, with destinations
  written onto their use blocks as settlement would: the read model must
  place, count and scope them without double counting a call that names
  several hosts.
  """

  use Ixway.DataCase, async: true, group: :corpus

  alias Ixway.Observe.{ContentBlock, NetworkUsage, ToolCall}
  alias Ixway.Org.Mapping
  alias Ixway.Query.Filter
  alias Ixway.TreeCorpus

  @mapping Mapping.global([], [], [], [], %{})

  defp target(category, host, opts) do
    %{
      "category" => category,
      "host" => host,
      "port" => opts[:port],
      "scheme" => opts[:scheme],
      "executed_by" => opts[:executed_by] || "agent",
      "confidence" => opts[:confidence] || "parsed",
      "via" => opts[:via] || "curl"
    }
  end

  defp mark(call, targets) do
    Repo.update_all(from(c in ContentBlock, where: c.hash == ^call.use_block_hash),
      set: [tool_network: %{"v" => 1, "targets" => targets}]
    )
  end

  setup do
    TreeCorpus.seed_and_derive()

    [a, b, c, d] =
      Repo.all(
        from t in ToolCall,
          where: t.tool_name == "Bash" and not is_nil(t.use_block_hash),
          order_by: [t.inserted_at, t.id],
          limit: 4
      )

    # One call reaching two hosts, a second call to one of them, a provider
    # search with no host, and a loopback request.
    mark(a, [
      target("http", "api.github.com", scheme: "https"),
      target("remote_shell", "prod.example.com", via: "ssh", port: 2222)
    ])

    mark(b, [target("http", "api.github.com", scheme: "https")])

    mark(c, [
      target("web_search", nil, executed_by: "provider", confidence: "exact", via: "WebSearch")
    ])

    mark(d, [target("http", "localhost", port: 4000, scheme: "http")])
    Repo.update_all(from(t in ToolCall, where: t.id == ^a.id), set: [is_error: true])

    %{session_id: a.session_id}
  end

  defp report(filter \\ all()), do: NetworkUsage.report(filter, mapping: @mapping)

  defp all, do: Filter.new(:requests) |> Map.put(:time_range, %{window: :all, from: nil, to: nil})

  test "hosts count each call once, with scope, ports and programs" do
    %{hosts: hosts} = report()
    by_host = Map.new(hosts, &{&1.host, &1})

    assert %{calls: 2, errors: 1, scope: "public", categories: ["http"], vias: ["curl"]} =
             by_host["api.github.com"]

    assert %{calls: 1, ports: [2222], categories: ["remote_shell"], vias: ["ssh"]} =
             by_host["prod.example.com"]

    assert %{scope: "loopback", ports: [4000]} = by_host["localhost"]
    assert hd(hosts).host == "api.github.com"
  end

  test "categories and totals count distinct calls, not targets" do
    %{categories: categories, totals: totals} = report()
    by_category = Map.new(categories, &{&1.category, &1})

    assert %{calls: 3, hosts: 2, unnamed_calls: 0, by_executor: %{"agent" => 3}} =
             by_category["http"]

    assert %{calls: 1, hosts: 0, unnamed_calls: 1, by_executor: %{"provider" => 1}} =
             by_category["web_search"]

    assert totals.network_calls == 4
    assert totals.errors == 1
    assert totals.hosts == 3
    assert totals.public_hosts == 2
    assert totals.loopback_hosts == 1
    assert totals.provider_calls == 1
    assert totals.tool_calls > totals.network_calls
    assert totals.sessions >= 1
  end

  test "a window that excludes every carrying request reads nothing" do
    filter =
      Filter.new(:requests)
      |> Map.put(:time_range, %{
        window: nil,
        from: ~U[2000-01-01 00:00:00Z],
        to: ~U[2000-01-02 00:00:00Z]
      })

    assert %{hosts: [], categories: [], totals: %{network_calls: 0, tool_calls: 0}} =
             report(filter)
  end

  describe "one host or category" do
    defp detail(subject), do: NetworkUsage.detail(all(), subject, mapping: @mapping)

    test "a host's detail counts distinct calls and says how they reached it" do
      detail = detail({:host, "api.github.com"})

      assert %{calls: 2, errors: 1, people: 0} = detail.totals
      assert detail.totals.first_at && detail.totals.last_at
      assert detail.scope == "public"
      assert detail.hosts == []

      assert [%{tool_name: "Bash", via: "curl", category: "http", scheme: "https", calls: 2}] =
               detail.methods

      # Nobody is mapped: one unattributed person row holding every call.
      assert [%{id: nil, calls: 2, errors: 1}] = detail.people
      assert detail.sessions |> Enum.map(& &1.calls) |> Enum.sum() == 2
    end

    test "a category lists its hosts, then the calls naming none" do
      http = detail({:category, "http"})
      assert http.totals.calls == 3
      assert [%{host: "api.github.com", calls: 2}, %{host: "localhost", calls: 1}] = http.hosts

      search = detail({:category, "web_search"})
      assert [%{host: nil, calls: 1}] = search.hosts
      assert [%{via: "WebSearch", executed_by: "provider"}] = search.methods
    end

    test "nothing in scope is nil" do
      assert detail({:host, "nowhere.example"}) == nil
      assert detail({:category, "database"}) == nil
    end
  end

  test "a session's destinations need no window", %{session_id: session_id} do
    %{destinations: destinations, network_calls: calls, tool_calls: tool_calls} =
      NetworkUsage.session(session_id)

    assert calls >= 1
    assert tool_calls >= calls

    github = Enum.find(destinations, &(&1.host == "api.github.com"))
    assert %{category: "http", scope: "public", executed_by: "agent"} = github
    # Each destination names its calls, one id per distinct call counted.
    assert length(github.call_ids) == github.calls
    assert Enum.all?(github.call_ids, &match?({:ok, _}, Ecto.UUID.cast(&1)))
  end
end
