defmodule Ixway.Efficiency.ConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import Ixway.SettingsFixtures, only: [preserve_settings: 1]
  alias Ecto.Adapters.SQL.Sandbox

  alias Ixway.{
    Access,
    AccountsFixtures,
    Commands,
    Efficiency,
    EfficiencyFixtures,
    Execution,
    Repo
  }

  alias Ixway.Accounts.{AccessAudit, User}

  alias Ixway.Efficiency.{
    Assessment,
    Catalog,
    Finding,
    Occurrence,
    Replay,
    Review,
    Run,
    Scan,
    Scans,
    Worker
  }

  alias Ixway.Gateway.{Key, KeyCache}
  alias Ixway.Observe.Blocks.Sequence
  alias Ixway.Observe.Blocks.Store, as: BlockStore
  alias Ixway.Operator.Settings

  @moduletag timeout: 60_000

  defmodule BarrierSource do
    @behaviour Ixway.Efficiency.Detector

    @impl true
    def candidates(snapshot, config) do
      candidates = Replay.candidates(snapshot, config)
      send(Process.get(:efficiency_coordinator), {:snapshot_ready, self()})

      receive do
        :import -> candidates
      after
        10_000 -> raise "concurrent analysis import barrier timed out"
      end
    end
  end

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    :ok = Sandbox.mode(Repo, {:shared, self()})

    source =
      preserve_settings(~w(query.enabled insights.individual_level insights.min_group_size))

    for {name, value} <- [
          {"query.enabled", true},
          {"insights.individual_level", true},
          {"insights.min_group_size", 1}
        ] do
      {:ok, _} = Settings.put(name, value, nil, source)
    end

    user = AccountsFixtures.user_fixture(%{role: "owner"})

    {:ok, project} =
      Execution.create_project(%{
        name: "Concurrency",
        slug: "eff-concurrency-#{Ecto.UUID.generate()}"
      })

    prior_types = Repo.all(from t in "efficiency_types", select: t.id)
    prior_hashes = Repo.all(from c in "content_blocks", select: c.hash)
    prior_chunks = Repo.all(from c in "capture_chunks", select: c.hash)

    on_exit(fn ->
      :ok = Sandbox.checkout(Repo, sandbox: false)

      try do
        cleanup(project.id, user.id, prior_types, prior_hashes, prior_chunks)
      after
        Sandbox.checkin(Repo)
      end
    end)

    key =
      Repo.insert!(%Key{
        name: "Concurrent #{Ecto.UUID.generate()}",
        project_id: project.id,
        key_hash: :crypto.strong_rand_bytes(32),
        custody_kind: "personal",
        owner_user_id: user.id
      })

    fixture = EfficiencyFixtures.seed(project: project, key: key)
    KeyCache.await_idle()
    # Setup may share its connection with derivation helpers. Contenders must
    # each own a separate committed checkout, never that shared connection.
    :ok = Sandbox.mode(Repo, :manual)
    :ok = Sandbox.checkout(Repo, sandbox: false)
    %{caller: Access.scope(user), fixture: fixture}
  end

  test "simultaneous worker imports share one finding and occurrence footprint", ctx do
    original = Application.get_env(:ixway, Efficiency)
    Application.put_env(:ixway, Efficiency, sources: %{"concurrent.fixture" => BarrierSource})

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Efficiency, original),
        else: Application.delete_env(:ixway, Efficiency)
    end)

    args =
      Commands.actor(ctx.caller)
      |> Map.merge(%{
        "project_id" => ctx.fixture.project.id,
        "since" => DateTime.to_iso8601(ctx.fixture.since),
        "until" => DateTime.to_iso8601(ctx.fixture.until),
        "source" => "concurrent.fixture"
      })

    tasks = contenders(fn -> Worker.perform(%Oban.Job{args: args}) end)

    try do
      release(tasks, :start)
      for _ <- tasks, do: assert_receive({:snapshot_ready, _pid}, 10_000)
      release(tasks, :import)
      assert Enum.map(tasks, &Task.await(&1, 20_000)) == [:ok, :ok]
      project = ctx.fixture.project.id
      assert Repo.aggregate(from(f in Finding, where: f.project_id == ^project), :count) == 1
      finding = Repo.one!(from f in Finding, where: f.project_id == ^project)

      assert Repo.aggregate(from(o in Occurrence, where: o.finding_id == ^finding.id), :count) ==
               4

      assert Repo.aggregate(from(a in Assessment, where: a.finding_id == ^finding.id), :count) ==
               1

      assert Repo.aggregate(from(r in Run, where: r.project_id == ^project), :count) == 2
    after
      Enum.each(tasks, &Task.shutdown(&1, :brutal_kill))
    end
  end

  test "independent concurrent review transactions admit exactly one expected revision", ctx do
    assert {:ok, %{finding_ids: [id]}} =
             Efficiency.analyze(ctx.caller, ctx.fixture.project.id,
               since: ctx.fixture.since,
               until: ctx.fixture.until
             )

    tasks =
      contenders(fn ->
        Efficiency.review(ctx.caller, id, %{
          expected_revision: 0,
          status: "dismissed",
          rationale: "Required reference"
        })
      end)

    try do
      release(tasks, :start)
      results = Enum.map(tasks, &Task.await(&1, 20_000))
      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert Enum.count(results, &(&1 == {:error, :conflict})) == 1
      assert Repo.aggregate(from(r in Review, where: r.finding_id == ^id), :count) == 1
      assert Repo.get!(Finding, id).review_revision == 1
    after
      Enum.each(tasks, &Task.shutdown(&1, :brutal_kill))
    end
  end

  test "independent consolidated reviews admit one revision without rewriting examples", ctx do
    assert {:ok, %{finding_ids: [example_id]}} =
             Efficiency.analyze(ctx.caller, ctx.fixture.project.id,
               since: ctx.fixture.since,
               until: ctx.fixture.until
             )

    {:ok, [issue]} = Efficiency.issues(ctx.caller, project_id: ctx.fixture.project.id)
    {:ok, detail} = Efficiency.issue(ctx.caller, issue.id)

    tasks =
      contenders(fn ->
        Efficiency.review_issue(ctx.caller, issue.id, %{
          expected_revision: 0,
          evidence_revision: detail.review_evidence_revision,
          status: "dismissed",
          rationale: "Necessary references across the examples"
        })
      end)

    try do
      release(tasks, :start)
      results = Enum.map(tasks, &Task.await(&1, 20_000))
      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert Enum.count(results, &(&1 == {:error, :conflict})) == 1

      assert Repo.aggregate(
               from(r in Efficiency.IssueReview, where: r.issue_id == ^issue.id),
               :count
             ) == 1

      assert Repo.get!(Efficiency.Issue, issue.id).review_revision == 1
      assert Repo.get!(Finding, example_id).review_revision == 0
    after
      Enum.each(tasks, &Task.shutdown(&1, :brutal_kill))
    end
  end

  test "independent workers commit one checkpoint and one continuation", ctx do
    {:ok, job} =
      Efficiency.enqueue(ctx.caller, ctx.fixture.project.id,
        since: ctx.fixture.since,
        until: ctx.fixture.until,
        request_limit: 1
      )

    id = job.args["scan_id"]
    tasks = contenders(fn -> Scans.perform(id, 0) end)

    try do
      release(tasks, :start)
      assert Enum.map(tasks, &Task.await(&1, 20_000)) == [:ok, :ok]
      assert Repo.get!(Scan, id).revision == 1
      assert Repo.get!(Scan, id).pages == 1
      project = ctx.fixture.project.id
      assert Repo.aggregate(from(r in Run, where: r.project_id == ^project), :count) == 1

      assert Repo.aggregate(
               from(j in Oban.Job,
                 where:
                   fragment("?->>'scan_id' = ?", j.args, ^id) and
                     fragment("?->>'page_revision' = '1'", j.args)
               ),
               :count
             ) == 1
    after
      Enum.each(tasks, &Task.shutdown(&1, :brutal_kill))
    end
  end

  defp contenders(fun) do
    coordinator = self()

    tasks =
      for _ <- 1..2 do
        Task.async(fn ->
          :ok = Sandbox.checkout(Repo, sandbox: false)
          Process.put(:efficiency_coordinator, coordinator)

          try do
            %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
            send(coordinator, {:connection_ready, self(), backend})

            receive do
              :start -> fun.()
            after
              10_000 -> raise "concurrent transaction start barrier timed out"
            end
          after
            Sandbox.checkin(Repo)
          end
        end)
      end

    backends =
      for _ <- tasks do
        assert_receive {:connection_ready, _pid, backend}, 10_000
        backend
      end

    assert length(Enum.uniq(backends)) == 2
    tasks
  end

  defp release(tasks, message), do: Enum.each(tasks, &send(&1.pid, message))

  defp cleanup(project, user, prior_types, prior_hashes, prior_chunks) do
    request_ids =
      Repo.all(
        from r in "gateway_requests",
          where: r.project_id == type(^project, :binary_id),
          select: r.id
      )

    hashes =
      Repo.all(
        from b in "request_blocks",
          where: b.gateway_request_id in ^request_ids,
          select: b.block_hash
      )
      |> Enum.uniq()

    chunk_hashes =
      Repo.all(
        from c in "raw_captures",
          where: c.gateway_request_id in ^request_ids,
          select: c.request_chunks
      )
      |> List.flatten()
      |> Enum.uniq()

    fresh_chunks = chunk_hashes -- prior_chunks
    fresh_hashes = hashes -- prior_hashes
    catalog_ids = Enum.map(Catalog.shipped(), & &1["type_id"])
    catalog_versions = Catalog.shipped() |> Enum.map(& &1["type_version"]) |> Enum.uniq()
    text_request_ids = Enum.map(request_ids, &Ecto.UUID.load!/1)

    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock($1)", [BlockStore.references_lock()])

      Repo.delete_all(
        from a in AccessAudit, where: fragment("?->>'project_id'", a.metadata) == ^project
      )

      Repo.delete_all(
        from j in Oban.Job,
          where:
            fragment("?->>'project_id'", j.args) == ^project or
              fragment("?->>'request_id'", j.args) in ^text_request_ids
      )

      Repo.delete_all(from f in Finding, where: f.project_id == ^project)
      Repo.delete_all(from r in Run, where: r.project_id == ^project)
      Repo.delete_all(from s in "sessions", where: s.project_id == type(^project, :binary_id))

      Repo.update_all(from(r in "gateway_requests", where: r.id in ^request_ids),
        set: [prefix_parent_id: nil, prefix_delta: nil]
      )

      Repo.delete_all(from c in "raw_captures", where: c.gateway_request_id in ^request_ids)

      Repo.delete_all(
        from c in "capture_chunks",
          where: c.hash in ^fresh_chunks,
          where:
            fragment(
              "NOT EXISTS (SELECT 1 FROM raw_captures r WHERE ? = ANY(r.request_chunks))",
              c.hash
            )
      )

      Sequence.release(request_ids)
      Repo.delete_all(from r in "gateway_requests", where: r.id in ^request_ids)
      # The change log is append-only: its rows go before the project and
      # person they name would null them (ADR-0281 decision 5).
      Repo.delete_all(
        from c in "configuration_changes",
          where:
            c.project_id == type(^project, :binary_id) or
              c.changed_by_id == type(^user, :binary_id)
      )

      Repo.delete_all(from k in Key, where: k.project_id == ^project)
      Repo.delete_all(from p in "principals", where: p.project_id == type(^project, :binary_id))
      Repo.delete_all(from o in "org_units", where: o.project_id == type(^project, :binary_id))
      Repo.delete_all(from p in "projects", where: p.id == type(^project, :binary_id))
      Repo.delete_all(from a in AccessAudit, where: a.actor_id == ^user)
      Repo.delete_all(from u in User, where: u.id == ^user)

      Repo.delete_all(
        from t in "efficiency_types",
          where:
            t.id not in ^prior_types and t.type_id in ^catalog_ids and
              t.type_version in ^catalog_versions
      )

      Repo.delete_all(
        from c in "content_blocks",
          where: c.hash in ^fresh_hashes,
          where:
            fragment(
              "NOT EXISTS (SELECT 1 FROM request_blocks b WHERE b.block_hash = ?) AND NOT EXISTS (SELECT 1 FROM message_blocks b WHERE b.block_hash = ?) AND NOT EXISTS (SELECT 1 FROM token_attributions a WHERE a.block_hash = ?) AND NOT EXISTS (SELECT 1 FROM tool_calls t WHERE t.use_block_hash = ? OR t.result_block_hash = ?)",
              c.hash,
              c.hash,
              c.hash,
              c.hash,
              c.hash
            )
      )
    end)
  end
end
