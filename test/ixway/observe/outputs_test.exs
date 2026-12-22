defmodule Ixway.Observe.OutputsTest do
  @moduledoc """
  The durable outputs entity (ADR-0067) derived over the hand-authored
  `outputs-synthetic` session: what mints, how it re-anchors across a plain
  reingest and a thread reset, what the storage tiers withhold, and that no
  stored value carries a username.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe.{Accretion, Output, OutputAttribution, Outputs, ToolCall}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.OutputsCorpus

  @home_prefixes ["/Users/", "/home/"]

  describe "derivation over the synthetic session" do
    test "mints one output per concrete thing, with the roles that produced it" do
      session_id = OutputsCorpus.seed_and_derive()

      outputs = Repo.all(from o in Output, order_by: [asc: o.observed_at, asc: o.kind])
      by_locator = Map.new(outputs, &{&1.locator, &1})

      # The Write: a repo-relative path, home prefix gone, workspace stated.
      assert %Output{kind: "file", locator_kind: "path", title: "outputs.ex"} =
               file = by_locator["lib/example/outputs.ex"]

      assert file.workspace == "~/code/example"
      assert file.confidence == "inferred"
      assert file.provenance == "input"
      assert file.evidence == %{"tool" => "Write"}

      # The summary-line commit: exact, titled, branched, with its stat line.
      assert %Output{kind: "commit", confidence: "exact", provenance: "result"} =
               commit = by_locator["0123abc"]

      assert commit.title == "feat: outputs"
      assert commit.branch == "feat/outputs"
      assert commit.evidence["files_changed"] == 1
      assert commit.evidence["co_authored_by"] == "Claude <noreply@anthropic.com>"

      # The -q commit read off `git log --oneline -1`: inferred, still a sha.
      assert %Output{kind: "commit", confidence: "inferred", title: "chore: follow-up"} =
               by_locator["0123abd"]

      # The PR: exact URL, repository from the URL, title from the command.
      assert %Output{kind: "pull_request", confidence: "exact"} =
               pr = by_locator["https://github.com/example/repo/pull/1"]

      assert pr.repository == "github.com/example/repo"
      assert pr.title == "feat: outputs"
      assert pr.branch == "feat/outputs"

      # The failed commit minted nothing; nothing else did either.
      assert length(outputs) == 4

      # Every output anchors to its session, its agent, its turn and its call.
      for output <- outputs do
        assert output.session_id == session_id
        assert output.agent_id
        assert output.turn_id
        assert output.tool_call_id
        assert output.observed_at
      end

      # Roles: the push in exchange 4 attributes `pushed` to the -q commit
      # produced in exchange 3 — two rows on one output, not a rewrite.
      roles =
        Repo.all(
          from at in OutputAttribution,
            join: o in Output,
            on: o.id == at.output_id,
            select: {o.locator, at.role, at.tool_use_id}
        )
        |> MapSet.new()

      assert MapSet.member?(roles, {"0123abd", "produced", "toolu_out_03"})
      assert MapSet.member?(roles, {"0123abd", "pushed", "toolu_out_04"})
      assert MapSet.member?(roles, {"0123abc", "produced", "toolu_out_02"})
      assert MapSet.member?(roles, {"lib/example/outputs.ex", "produced", "toolu_out_01"})

      assert MapSet.member?(
               roles,
               {"https://github.com/example/repo/pull/1", "opened", "toolu_out_05"}
             )

      assert MapSet.size(roles) == 5
    end

    test "the session's one repository fills the commits and files that named none" do
      OutputsCorpus.seed_and_derive()

      repositories =
        Repo.all(from o in Output, where: o.kind in ~w(commit file), select: o.repository)

      assert repositories != []
      assert Enum.all?(repositories, &(&1 == "github.com/example/repo"))
    end

    test "for_session links out where the repository resolves and in where it does not" do
      session_id = OutputsCorpus.seed_and_derive()

      # Off by default: a locator is captured content, and linking to it is
      # the project's decision (ADR-0067).
      assert Enum.all?(Outputs.for_session(session_id), &is_nil(&1.href))

      {:ok, _setting} = Settings.put("outputs.external_links", true)
      on_exit(fn -> :ets.delete(SettingsCache.table(), "outputs.external_links") end)
      rows = Outputs.for_session(session_id)

      assert Enum.find(rows, &(&1.locator == "0123abc")).href ==
               "https://github.com/example/repo/commit/0123abc"

      assert Enum.find(rows, &(&1.kind == "pull_request")).href ==
               "https://github.com/example/repo/pull/1"

      assert Enum.find(rows, &(&1.kind == "file")).href == nil
      # One row per attribution: the pushed commit appears twice.
      assert Enum.count(rows, &(&1.locator == "0123abd")) == 2
    end
  end

  describe "reingest" do
    test "reingest twice, identical outputs" do
      OutputsCorpus.seed_and_derive()
      before = snapshot()

      OutputsCorpus.derive_all(OutputsCorpus.request_ids())

      assert snapshot() == before
      assert Repo.aggregate(Output, :count) == 4
    end

    test "a thread reset nilifies the row pointers and a rebuild re-anchors them by (session, tool_use_id)" do
      session_id = OutputsCorpus.seed_and_derive()
      before = snapshot()
      ids_before = Repo.all(from o in Output, select: o.id) |> Enum.sort()

      :ok = Accretion.reset(session_id)

      # Same rows, pointers gone: the thread they pointed into no longer exists.
      assert Repo.aggregate(Output, :count) == 4
      assert Repo.aggregate(from(o in Output, where: is_nil(o.tool_call_id)), :count) == 4

      assert Repo.aggregate(from(at in OutputAttribution, where: is_nil(at.turn_id)), :count) ==
               5

      OutputsCorpus.derive_all(OutputsCorpus.request_ids())

      assert snapshot() == before
      assert Repo.all(from o in Output, select: o.id) |> Enum.sort() == ids_before

      # Every pointer re-anchored, and to the call that now carries the id.
      for output <- Repo.all(Output) do
        call = Repo.get!(ToolCall, output.tool_call_id)
        assert call.tool_use_id == output.tool_use_id
        assert call.session_id == output.session_id
        assert output.turn_id
      end

      assert Repo.aggregate(from(at in OutputAttribution, where: is_nil(at.tool_call_id)), :count) ==
               0
    end
  end

  describe "storage tiers" do
    test "a key with no retained content mints no outputs" do
      OutputsCorpus.seed_and_derive(store_content: false)

      assert Repo.aggregate(Output, :count) == 0
      assert Repo.aggregate(OutputAttribution, :count) == 0
    end

    test "outputs.free_text: false stores locators but no title or evidence" do
      {:ok, _setting} = Settings.put("outputs.free_text", false)
      on_exit(fn -> :ets.delete(SettingsCache.table(), "outputs.free_text") end)

      OutputsCorpus.seed_and_derive()

      outputs = Repo.all(Output)
      assert length(outputs) == 4
      assert Enum.all?(outputs, &is_nil(&1.title))
      assert Enum.all?(outputs, &(&1.evidence == %{}))
      # Tier 1 survives: locators, repository, branch, workspace.
      assert Enum.any?(outputs, &(&1.locator == "0123abc"))
      assert Enum.all?(outputs, &(&1.repository == "github.com/example/repo"))
    end
  end

  describe "privacy" do
    test "no stored locator, workspace, or evidence value carries a home prefix" do
      OutputsCorpus.seed_and_derive()

      values =
        Repo.all(from o in Output, select: {o.locator, o.workspace, o.evidence, o.title})
        |> Enum.flat_map(fn {locator, workspace, evidence, title} ->
          [locator, workspace, title | Map.values(evidence)]
        end)
        |> Enum.filter(&is_binary/1)

      assert values != []

      for value <- values, prefix <- @home_prefixes do
        refute String.contains?(value, prefix), "#{inspect(value)} carries #{prefix}"
      end
    end
  end

  # Everything derivation is responsible for, minus the ids it mints.
  defp snapshot do
    outputs =
      Repo.all(
        from o in Output,
          order_by: [asc: o.kind, asc: o.locator],
          select:
            {o.kind, o.locator_kind, o.locator, o.repository, o.workspace, o.branch, o.title,
             o.provenance, o.confidence, o.evidence, o.observed_at, o.tool_use_id}
      )

    attributions =
      Repo.all(
        from at in OutputAttribution,
          join: o in Output,
          on: o.id == at.output_id,
          order_by: [asc: o.locator, asc: at.role],
          select: {o.locator, at.role, at.tool_use_id}
      )

    {outputs, attributions}
  end
end
