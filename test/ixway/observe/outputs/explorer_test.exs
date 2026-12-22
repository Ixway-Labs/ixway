defmodule Ixway.Observe.Outputs.ExplorerTest do
  @moduledoc """
  The `/outputs` readers (ADR-0067 slice 2) over the synthetic session:
  the list narrows from a filter through the `:outputs` bindings, the
  coverage states its denominators, spend is two labelled figures and
  never a partition, and related outputs are read from the session.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe.Output
  alias Ixway.Observe.Outputs.Explorer
  alias Ixway.OutputsCorpus
  alias Ixway.Query.Filter

  setup do
    session_id = OutputsCorpus.seed_and_derive()

    %{
      session_id: session_id,
      commit: Repo.one!(from o in Output, where: o.locator == "0123abc"),
      quiet: Repo.one!(from o in Output, where: o.locator == "0123abd"),
      written: Repo.one!(from o in Output, where: o.kind == "file"),
      pr: Repo.one!(from o in Output, where: o.kind == "pull_request")
    }
  end

  defp filter(clauses) do
    Enum.reduce(clauses, Filter.new(:outputs), &Filter.put(&2, &1))
  end

  describe "list/2 and coverage/1" do
    test "list every output newest first, and narrow by kind, repository, confidence, resolution",
         ctx do
      all = Explorer.list(Filter.new(:outputs))
      assert length(all) == 4
      assert Enum.map(all, & &1.kind) == ~w(pull_request commit commit file)
      assert hd(all).asserted_key == OutputsCorpus.name()
      assert Enum.all?(all, &is_nil(&1.href))

      assert [%{id: pr_id}] = Explorer.list(filter([{:kind, :eq, "pull_request"}]))
      assert pr_id == ctx.pr.id

      assert length(Explorer.list(filter([{:repository, :eq, "github.com/example/repo"}]))) == 4
      assert Explorer.list(filter([{:repository, :eq, "github.com/other/repo"}])) == []

      exact = Explorer.list(filter([{:confidence, :eq, "exact"}]))
      assert Enum.map(exact, & &1.locator) |> Enum.sort() == ["0123abc", ctx.pr.locator]

      assert length(Explorer.list(filter([{:resolution, :eq, "unresolved"}]))) == 4
      assert Explorer.list(filter([{:resolution, :eq, "resolved"}])) == []

      Repo.update_all(from(o in Output, where: o.id == ^ctx.pr.id),
        set: [resolution: %{"state" => "merged"}]
      )

      assert [%{id: ^pr_id}] = Explorer.list(filter([{:resolution, :eq, "resolved"}]))
    end

    test "a window on observed_at and a key on the producing request both narrow", ctx do
      assert length(Explorer.list(%{Filter.new(:outputs) | time_range: %{window: :hour}})) == 4

      old = DateTime.add(DateTime.utc_now(), -3, :day)
      Repo.update_all(from(o in Output, where: o.id == ^ctx.written.id), set: [observed_at: old])

      assert length(Explorer.list(%{Filter.new(:outputs) | time_range: %{window: :hour}})) == 3

      key = hd(Explorer.list(Filter.new(:outputs))).key_name
      assert is_binary(key)
      assert length(Explorer.list(filter([{:key, :eq, key}]))) == 4
      assert Explorer.list(filter([{:key, :eq, "nobody"}])) == []
    end

    test "coverage states outputs, sessions, repositories and the kind mix", ctx do
      assert %{outputs: 4, sessions: 1, repositories: 1, by_kind: by_kind} =
               Explorer.coverage(Filter.new(:outputs))

      assert by_kind == [
               %{kind: "commit", count: 2},
               %{kind: "file", count: 1},
               %{kind: "pull_request", count: 1}
             ]

      assert %{outputs: 1, by_kind: [%{kind: "pull_request", count: 1}]} =
               Explorer.coverage(filter([{:id, :eq, ctx.pr.id}]))
    end
  end

  describe "trend/2" do
    test "counts outputs per period by kind, and agrees with the kind mix", _ctx do
      weekly = Explorer.trend(Filter.new(:outputs), :week)
      by_kind = Enum.group_by(weekly, & &1.kind, & &1.count)
      coverage = Explorer.coverage(Filter.new(:outputs))

      assert Map.new(by_kind, fn {kind, counts} -> {kind, Enum.sum(counts)} end) ==
               Map.new(coverage.by_kind, &{&1.kind, &1.count})

      # A week starts on Monday; a day bucket is the day itself.
      assert Enum.all?(weekly, &(Date.day_of_week(&1.period) == 1))
      assert Enum.sum(Enum.map(Explorer.trend(Filter.new(:outputs), :day), & &1.count)) == 4
    end

    test "narrows with the filter", _ctx do
      only_files = Explorer.trend(filter([{:kind, :eq, "file"}]), :week)
      assert Enum.map(only_files, & &1.kind) |> Enum.uniq() == ["file"]
    end
  end

  describe "get/1, timeline/1 and turn/1" do
    test "one output with its session, its steps and its producing turn", ctx do
      assert %{kind: "commit", locator: "0123abd", evidence: evidence} =
               output = Explorer.get(ctx.quiet.id)

      assert is_map(evidence)
      assert output.session_id == ctx.session_id
      assert output.asserted_key == OutputsCorpus.name()

      # Produced in one call, pushed in the next: two steps, in order.
      assert [
               %{role: "produced", tool_use_id: "toolu_out_03"},
               %{role: "pushed", tool_use_id: "toolu_out_04"}
             ] =
               steps = Explorer.timeline(ctx.quiet.id)

      assert Enum.all?(steps, &(&1.tool_name == "Bash" and is_integer(&1.seq)))

      assert %{seq: seq, summary: nil} = Explorer.turn(output.turn_id)
      assert is_integer(seq)

      assert Explorer.get("not-a-uuid") == nil
      assert Explorer.get(Ecto.UUID.generate()) == nil
      assert Explorer.turn(nil) == nil
    end
  end

  describe "costs/1" do
    test "turn cost and session cost through the turn, each with its unpriced count", ctx do
      output = Explorer.get(ctx.commit.id)

      # The corpus prices nothing: absence is an unpriced count, never $0.
      assert %{turn: turn, session_through: through} = Explorer.costs(output)
      assert turn.cost_usd == nil and turn.unpriced == turn.requests and turn.requests > 0
      assert through.cost_usd == nil and through.unpriced == through.requests
      assert through.requests >= turn.requests

      # Price the session: the turn's figure is its serving requests, the
      # session's is everything that had arrived by the producing request.
      Repo.update_all(
        from(r in "gateway_requests", where: r.session_id == ^OutputsCorpus.name()),
        set: [cost_usd: Decimal.new("0.01"), unpriced: false]
      )

      assert %{turn: turn, session_through: through} = Explorer.costs(output)
      assert Decimal.equal?(turn.cost_usd, Decimal.mult(Decimal.new("0.01"), turn.requests))
      assert turn.unpriced == 0
      assert Decimal.equal?(through.cost_usd, Decimal.mult(Decimal.new("0.01"), through.requests))
      assert Decimal.compare(through.cost_usd, turn.cost_usd) != :lt

      assert %{turn: %{requests: 0, cost_usd: nil}} = Explorer.costs(%{output | turn_id: nil})
    end
  end

  describe "related/1 and the groupings" do
    test "a pull request's commits, a commit's files and pull request, a file's commits", ctx do
      pr = Explorer.get(ctx.pr.id)

      assert [%{label: label, outputs: commits}] = Explorer.related(pr)
      assert label =~ "as the session shows them"
      assert Enum.map(commits, & &1.locator) |> Enum.sort() == ["0123abc", "0123abd"]

      commit = Explorer.get(ctx.commit.id)

      assert [%{outputs: [%{kind: "file"}]}, %{outputs: [%{id: pr_id}]}] =
               Explorer.related(commit)

      assert pr_id == ctx.pr.id

      written = Explorer.get(ctx.written.id)
      assert [%{outputs: files_commits}] = Explorer.related(written)
      assert length(files_commits) == 2

      # A commit on another branch is not in this pull request.
      Repo.update_all(from(o in Output, where: o.id == ^ctx.quiet.id), set: [branch: "elsewhere"])
      assert [%{outputs: [%{locator: "0123abc"}]}] = Explorer.related(Explorer.get(ctx.pr.id))
    end

    test "by_pull_request and by_repository group the listed page", ctx do
      rows = Explorer.list(Filter.new(:outputs))

      assert [%{pull_request: %{id: pr_id}, commits: commits}] = Explorer.by_pull_request(rows)
      assert pr_id == ctx.pr.id
      assert length(commits) == 2

      Repo.update_all(from(o in Output, where: o.id == ^ctx.quiet.id), set: [branch: "elsewhere"])
      rows = Explorer.list(Filter.new(:outputs))

      assert [%{pull_request: %{}, commits: [_one]}, %{pull_request: nil, commits: [loose]}] =
               Explorer.by_pull_request(rows)

      assert loose.locator == "0123abd"

      Repo.update_all(from(o in Output, where: o.id == ^ctx.written.id), set: [repository: nil])
      rows = Explorer.list(Filter.new(:outputs))

      assert [
               %{repository: "github.com/example/repo", outputs: three},
               %{repository: nil, outputs: [_]}
             ] =
               Explorer.by_repository(rows)

      assert length(three) == 3
    end
  end

  test "resolution/1 is a literal, never a blank" do
    assert Explorer.resolution(%{resolution: nil}) == "not resolved — no credential configured"
    assert Explorer.resolution(%{resolution: %{"state" => "merged"}}) == "state: merged"
  end
end
