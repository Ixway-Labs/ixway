defmodule Ixway.Efficiency.OverviewTest do
  use Ixway.DataCase, async: false

  import Ecto.Query
  alias Ixway.{Efficiency, EfficiencyFixtures, Repo}
  alias Ixway.Efficiency.Occurrence
  alias Ixway.MyUsageFixtures, as: Fixtures
  alias Ixway.Observe.ContentBlock
  alias Ixway.Operator.{Settings, SettingsCache}

  setup do
    settings = [
      {"query.enabled", true},
      {"query.prose_visible", true},
      {"insights.individual_level", true},
      {"insights.min_group_size", 1},
      {"insights.individual_narratives", true}
    ]

    table = SettingsCache.table()
    cached = Map.new(settings, fn {k, _} -> {k, :ets.lookup(table, k)} end)

    on_exit(fn ->
      for {k, rows} <- cached do
        :ets.delete(table, k)
        Enum.each(rows, &:ets.insert(table, &1))
      end
    end)

    for {key, value} <- settings, do: Settings.put(key, value, nil, "overview-test")

    project = Fixtures.project()
    alice = Fixtures.person(project)
    bob = Fixtures.person(project)

    owner =
      Ixway.Access.scope(
        Ixway.AccountsFixtures.user_fixture(%{
          role: "owner",
          people_read: true,
          content_read: true
        })
      )

    for f <- [alice.fixture, bob.fixture] do
      {:ok, _} = Efficiency.analyze(owner, project.id, since: f.since, until: f.until)
    end

    count_tokens()
    %{project: project, alice: alice, bob: bob, owner: owner}
  end

  test "one row per finding, with its type, tool, session and re-send figures", ctx do
    assert {:ok, overview} = Efficiency.overview(ctx.alice.scope, own_only: true)
    assert [example] = overview.examples

    assert example.type_id == "ixway.tool_result_replay"
    assert example.type_label == "Large tool result replay"
    assert example.tool == "read"
    assert example.session_id == ctx.alice.session_id
    assert example.requests == 4
    assert example.resent == 3
    assert example.tokens > 0
    assert example.bytes > 0
    assert example.result_bytes > 0
    assert example.review_state == "open"
    assert example.cache_total == 0
    assert overview.replay.cache_hit_share == nil

    assert [%{type_id: "ixway.tool_result_replay", findings: 1, requests: 4}] = overview.by_type
    assert Enum.all?(overview.by_day, &(&1.type_id == "ixway.tool_result_replay"))
    assert Enum.sum(Enum.map(overview.by_day, & &1.requests)) == 4
    assert %{findings: 1, recommendations: 1, requests: 4, sessions: 1} = overview.totals
    assert overview.replay.tokens == example.tokens
    assert overview.replay.findings == 1
  end

  test "the page shares evidence reads without changing either population", ctx do
    {:ok, expected_issues} = Efficiency.issues(ctx.owner, limit: 50)
    {:ok, expected_overview} = Efficiency.overview(ctx.owner)
    parent = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        # Impacts read in bounded tasks, which name the page's caller.
        callers = [self() | Process.get(:"$callers", [])]

        if parent in callers and metadata[:source] == "efficiency_findings",
          do: send(parent, {:children_read, handler})
      end,
      nil
    )

    try do
      assert {:ok, page} = Efficiency.findings_page(ctx.owner, limit: 50)
      assert page.issues == expected_issues
      assert page.overview == expected_overview

      # Each recommendation's supporting findings are selected once even though
      # the recommendation occurs in both the table and the overview.
      # One more read is the by-type count query, which counts every listable
      # finding rather than the capped examples.
      for _ <- [:counts | expected_issues], do: assert_receive({:children_read, ^handler})
      refute_receive {:children_read, ^handler}
    after
      :telemetry.detach(handler)
    end
  end

  test "the shared page retains ownership, project and status filters", ctx do
    assert {:ok, page} =
             Efficiency.findings_page(ctx.alice.scope,
               own_only: true,
               project_id: ctx.project.id,
               limit: 1
             )

    assert [issue] = page.issues
    assert [example] = page.overview.examples
    assert issue.id == example.issue_id
    assert example.session_id == ctx.alice.session_id
    assert page.overview.totals.recommendations == 1

    assert {:ok, %{issues: [], overview: %{examples: []}}} =
             Efficiency.findings_page(ctx.alice.scope, own_only: true, status: "dismissed")

    # The table's limit never narrows the overview's separate population.
    assert {:ok, %{issues: [_], overview: %{examples: [_, _]}}} =
             Efficiency.findings_page(ctx.owner, limit: 1)

    assert {:error, :invalid_limit} = Efficiency.findings_page(ctx.owner, limit: 51)
  end

  test "authority withdrawn during a shared impact pass is refused before delivery", ctx do
    assert_withdrawn_during_impact(ctx, fn ->
      Repo.update_all(from(u in Ixway.Accounts.User, where: u.id == ^ctx.owner.actor_id),
        set: [status: "suspended"]
      )
    end)
  end

  test "disclosure withdrawn during a shared impact pass is refused before delivery", ctx do
    assert_withdrawn_during_impact(ctx, fn ->
      {:ok, _} = Settings.put("query.prose_visible", false, nil, "overview-test")
    end)
  end

  defp assert_withdrawn_during_impact(ctx, withdraw) do
    owner = self()
    handler = {__MODULE__, make_ref()}
    # Impacts read in bounded tasks: withdraw once, inside the first of them.
    once = :atomics.new(1, [])

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if owner in Process.get(:"$callers", []) and metadata[:source] == "efficiency_findings" and
             :atomics.compare_exchange(once, 1, 0, 1) == :ok do
          withdraw.()
          send(owner, {:authority_withdrawn, handler})
        end
      end,
      nil
    )

    try do
      assert {:error, :forbidden} = Efficiency.findings_page(ctx.owner, limit: 50)
      assert_receive {:authority_withdrawn, ^handler}
    after
      :telemetry.detach(handler)
    end
  end

  test "another member's findings never appear with own_only", ctx do
    {:ok, mine} = Efficiency.overview(ctx.alice.scope, own_only: true)
    {:ok, theirs} = Efficiency.overview(ctx.bob.scope, own_only: true)

    assert [a] = mine.examples
    assert [b] = theirs.examples
    refute a.id == b.id
    refute a.session_id == b.session_id
  end

  test "an owner reading the deployment sees every member's, narrowed by own_only", ctx do
    {:ok, all} = Efficiency.overview(ctx.owner)
    assert length(all.examples) == 2
    assert all.totals.recommendations == 2

    {:ok, own} = Efficiency.overview(ctx.owner, own_only: true)
    assert own.examples == []
    assert own.totals.findings == 0
    assert own.replay == nil
  end

  test "cache hits count only requests whose outcome was classified", ctx do
    [first, second | _] = ctx.alice.fixture.ids

    Repo.update_all(
      from(r in Ixway.Observe.RequestRecord, where: r.id in ^[first, second]),
      set: [cache_miss_class: "hit"]
    )

    {:ok, overview} = Efficiency.overview(ctx.alice.scope, own_only: true)
    assert [%{cache_hits: 2, cache_total: 2}] = overview.examples
    assert overview.replay.cache_hit_share == 1.0
  end

  test "a caller with no access gets nothing", ctx do
    quiet = Fixtures.person(ctx.project)
    assert {:ok, %{examples: []}} = Efficiency.overview(quiet.scope, own_only: true)
  end

  test "findings of different tools share one type and split by day", ctx do
    day = DateTime.utc_now() |> DateTime.add(-3 * 86_400)

    second =
      EfficiencyFixtures.seed(
        project: ctx.project,
        key: ctx.alice.fixture.key,
        tool: "bash",
        since: day,
        text: String.duplicate("A different reference. ", 900)
      )

    {:ok, _} =
      Efficiency.analyze(ctx.owner, ctx.project.id, since: second.since, until: second.until)

    count_tokens()

    {:ok, overview} = Efficiency.overview(ctx.alice.scope, own_only: true)
    assert overview.totals.findings == 2
    assert overview.examples |> Enum.map(& &1.tool) |> Enum.sort() == ["bash", "read"]
    assert [%{findings: 2}] = overview.by_type
    assert overview.by_day |> Enum.map(& &1.day) |> Enum.uniq() |> length() == 2
  end

  test "every registered type is listed, with replay figures kept to replay", ctx do
    retry =
      EfficiencyFixtures.seed_attempts(
        caller: ctx.owner,
        attempts:
          for(
            _ <- 1..3,
            do: %{tool: "Bash", input: %{"command" => "mix compile"}, error: true, result: "no"}
          )
      )

    {:ok, %{finding_ids: [retry_id]}} =
      Efficiency.analyze(ctx.owner, retry.project.id,
        type_id: "ixway.retry_streak",
        since: retry.since,
        until: retry.until
      )

    {:ok, overview} = Efficiency.overview(ctx.owner)
    row = Enum.find(overview.examples, &(&1.id == retry_id))

    assert row.type_id == "ixway.retry_streak"
    assert row.type_label == "Repeated unsuccessful attempts"
    assert row.tool == "Bash"
    assert row.metrics["failed_attempts"] == 3
    assert row.tokens == nil

    types = Map.new(overview.by_type, &{&1.type_id, &1.findings})
    assert types == %{"ixway.tool_result_replay" => 2, "ixway.retry_streak" => 1}
    assert Enum.any?(overview.by_day, &(&1.type_id == "ixway.retry_streak"))
    assert overview.totals.findings == 3
    # The tiles and By type read the same true counts, so they always agree.
    assert overview.totals.findings == Enum.sum_by(overview.by_type, & &1.findings)
    assert overview.totals.recommendations == Enum.sum_by(overview.by_type, & &1.recommendations)
    assert overview.totals.types == 2
    assert overview.replay.findings == 2
  end

  test "a tool definition finding names its tool from the definition block", ctx do
    defs =
      EfficiencyFixtures.seed(
        caller: ctx.owner,
        tools: [
          EfficiencyFixtures.tool_definition("read"),
          EfficiencyFixtures.tool_definition("deploy")
        ]
      )

    {:ok, %{finding_ids: ids}} =
      Efficiency.analyze(ctx.owner, defs.project.id,
        type_id: "ixway.tool_definition_exposure",
        since: defs.since,
        until: defs.until
      )

    {:ok, overview} = Efficiency.overview(ctx.owner, project_id: defs.project.id)
    rows = Enum.filter(overview.examples, &(&1.id in ids))

    assert rows |> Enum.map(& &1.tool) |> Enum.sort() == ["deploy", "read"]
    assert Enum.all?(rows, &(&1.type_label == "Tool definition exposure"))
    assert Enum.all?(rows, &(&1.metrics["distinct_requests"] == 4))
  end

  test "a status filter narrows the findings like the list does", ctx do
    assert {:ok, %{examples: []}} = Efficiency.overview(ctx.owner, status: "dismissed")
    assert {:ok, %{examples: [_, _]}} = Efficiency.overview(ctx.owner, status: "open")
  end

  # The fixtures carry no tokenizer; a measured count is what the page reads.
  defp count_tokens do
    hashes = Repo.all(from o in Occurrence, select: o.block_hash)

    Repo.update_all(
      from(c in ContentBlock, where: c.hash in ^hashes and is_nil(c.token_len)),
      set: [token_len: 100, tokenizer: "test"]
    )
  end
end
