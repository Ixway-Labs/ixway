defmodule Ixway.Efficiency.ToolDefinitionExposureTest do
  use Ixway.DataCase, async: false

  alias Ixway.{Access, AccountsFixtures, Efficiency, EfficiencyFixtures}
  alias Ixway.Efficiency.{Detector, Finding, Issue, Occurrence, Scan, Worker}
  alias Ixway.Efficiency.Prompts

  @type_id "ixway.tool_definition_exposure"

  defmodule Forged do
    @behaviour Ixway.Efficiency.Detector
    alias Ixway.Efficiency.ToolDefinitionExposure
    @impl true
    def candidates(snapshot, config) do
      snapshot
      |> ToolDefinitionExposure.candidates(config)
      |> Enum.map(&put_in(&1.metrics["definition_bytes"], 1))
    end
  end

  setup do
    user = AccountsFixtures.user_fixture(%{role: "owner"})
    %{caller: Access.scope(user)}
  end

  # "read" is the tool the fixture invokes once per session; "deploy" is
  # supplied on every request and never called; "lint" is under the threshold.
  defp seed(caller, opts \\ []) do
    tools =
      Keyword.get(opts, :tools, [
        EfficiencyFixtures.tool_definition("read"),
        EfficiencyFixtures.tool_definition("deploy"),
        EfficiencyFixtures.tool_definition("lint", 600)
      ])

    EfficiencyFixtures.seed(Keyword.merge([caller: caller, tools: tools], opts))
  end

  defp analyze(caller, f, opts \\ []),
    do:
      Efficiency.analyze(
        caller,
        f.project.id,
        Keyword.merge([type_id: @type_id, since: f.since, until: f.until], opts)
      )

  test "large definitions supplied in four requests are inventoried without token claims", %{
    caller: caller
  } do
    f = seed(caller)

    assert {:ok, snapshot} =
             Detector.detect(f.project.id,
               type_id: @type_id,
               since: f.since,
               until: f.until
             )

    assert snapshot.type_id == @type_id
    assert [_, _] = candidates = snapshot.candidates

    for candidate <- candidates do
      assert candidate.type_id == @type_id
      assert candidate.metrics["distinct_input_requests"] == 4
      assert candidate.metrics["input_positions"] == 4
      assert candidate.metrics["definition_bytes"] >= 4096
      assert candidate.metrics["loading_state"] == "unknown"
      assert candidate.metrics["model_input_tokens"] == nil
      assert candidate.metrics["estimated_avoidable_cost"] == nil
      assert candidate.provenance["loading_confidence"] == "unknown"
    end

    # The same window still yields replay's finding, under its own type.
    assert {:ok, replay} =
             Detector.detect(f.project.id, since: f.since, until: f.until)

    assert [%{type_id: "ixway.tool_result_replay"}] = replay.candidates
  end

  test "fewer than four supplying requests is not a finding", %{caller: caller} do
    f = seed(caller, requests: 3)
    assert {:ok, %{finding_ids: []}} = analyze(caller, f)
  end

  test "an edited definition is a separate version", %{caller: caller} do
    project = seed(caller, tools: [EfficiencyFixtures.tool_definition("read")]).project

    f =
      seed(caller,
        project: project,
        tools: [EfficiencyFixtures.tool_definition("read", 6000, " Now also lists globs.")]
      )

    window = [since: DateTime.add(f.since, -120), until: f.until]
    assert {:ok, %{finding_ids: ids}} = analyze(caller, %{f | since: window[:since]})
    assert length(ids) == 2
    assert Repo.aggregate(from(o in Occurrence, where: o.finding_id in ^ids), :count) == 8
  end

  test "persisted findings report same-name calls per supplying session and attribute no cost",
       %{caller: caller} do
    f = seed(caller)
    assert {:ok, %{finding_ids: [_, _] = ids}} = analyze(caller, f)

    findings = Repo.all(from x in Finding, where: x.id in ^ids)
    assert Enum.all?(findings, &(&1.type_id == @type_id))
    assert Enum.all?(findings, &(&1.grouping_version == "tool-definition-group.v1"))

    [issue] = Repo.all(from i in Issue, where: i.type_id == @type_id)
    assert issue.recommendation_key == "review_tool_definition_supply.v1"

    by_calls =
      Map.new(ids, fn id ->
        {:ok, detail} = Efficiency.get(caller, id)
        {detail.finding.metrics["same_name_invocations"], detail.finding}
      end)

    # "read" was invoked once in its one supplying session; "deploy" never was.
    assert %{1 => read, 0 => deploy} = by_calls
    assert read.title == "Large tool definition supplied repeatedly"
    assert read.metrics["supplied_without_observed_invocation"] == 0
    assert deploy.metrics["supplied_without_observed_invocation"] == 1
    assert deploy.metrics["supplying_sessions"] == 1
    assert deploy.metrics["distinct_requests"] == 4
    assert deploy.metrics["loading_state"] == "unknown"
    refute Map.has_key?(deploy.metrics, "estimated_attributable_input_cost_usd")
    refute Map.has_key?(deploy.metrics, "local_token_occurrences")

    assert {:ok, [listed]} =
             Efficiency.issues(caller, project_id: f.project.id, type_id: @type_id)

    assert listed.title == "Review which tool definitions are supplied to each request"
    assert listed.metrics["definitions"] == 2
    # Calls are matched per definition name, never pooled across definitions.
    assert listed.metrics["same_name_invocations"] == 1
    assert listed.metrics["supplied_definition_sessions"] == 2
  end

  test "a tool called from a Codex code-mode program is a same-name invocation (ADR-0285)",
       %{caller: caller} do
    mcp = "mcp__ops_records__query_carrier_rates"
    program = "const q = await tools.#{mcp}({lane: \"SEA-LAX\"});\ntext(JSON.stringify(q));\n"

    f =
      EfficiencyFixtures.seed_responses(
        caller: caller,
        requests: 4,
        items: fn i ->
          [
            %{
              "type" => "additional_tools",
              "tools" => [%{"tools" => [EfficiencyFixtures.tool_definition(mcp)]}]
            },
            %{"type" => "message", "role" => "user", "content" => "Quote the lane."},
            %{
              "type" => "custom_tool_call",
              "call_id" => "c1",
              "name" => "exec",
              "input" => program
            },
            %{
              "type" => "custom_tool_call_output",
              "call_id" => "c1",
              "output" => "Script completed\nWall time 0.1 seconds\nOutput:\n{}"
            }
            | for(
                n <- 1..i,
                do: %{"type" => "message", "role" => "user", "content" => "Step #{n}"}
              )
          ]
        end
      )

    assert {:ok, %{finding_ids: [id]}} = analyze(caller, f)
    assert {:ok, detail} = Efficiency.get(caller, id)
    # The wire only ever carried `exec`; the definition was still used.
    assert detail.finding.metrics["same_name_invocations"] == 1
    assert detail.finding.metrics["supplied_without_observed_invocation"] == 0
  end

  test "rerunning preserves one finding per definition and its occurrences", %{caller: caller} do
    f = seed(caller)
    assert {:ok, %{finding_ids: first}} = analyze(caller, f)
    assert {:ok, %{finding_ids: second}} = analyze(caller, f)
    assert Enum.sort(first) == Enum.sort(second)
    assert Repo.aggregate(from(o in Occurrence, where: o.finding_id in ^first), :count) == 8
  end

  test "an external source cannot alter a definition's measurements", %{caller: caller} do
    f = seed(caller)
    original = Application.get_env(:ixway, Efficiency)
    Application.put_env(:ixway, Efficiency, sources: %{"fixture.forged" => __MODULE__.Forged})

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Efficiency, original),
        else: Application.delete_env(:ixway, Efficiency)
    end)

    assert {:error, :invalid_candidates} = analyze(caller, f, source: "fixture.forged")
    assert Repo.aggregate(Finding, :count) == 0
  end

  test "manual paged scans of the type persist the same findings", %{caller: caller} do
    f = seed(caller)

    assert {:ok, job} =
             Efficiency.enqueue(caller, f.project.id,
               type_id: @type_id,
               since: f.since,
               until: f.until,
               request_limit: 1
             )

    scan = Repo.get!(Scan, job.args["scan_id"])
    assert scan.options["type_id"] == @type_id
    assert scan.options["method_version"] == "tool-definition-exposure.v2"
    drain(scan.id)

    assert %Scan{status: "complete", requests: 4} = Repo.get!(Scan, scan.id)
    assert Repo.aggregate(from(x in Finding, where: x.type_id == @type_id), :count) == 2
    assert Repo.aggregate(from(x in Finding, where: x.type_id != @type_id), :count) == 0
  end

  test "an enabled schedule starts one incremental scan per registered type", %{caller: caller} do
    f = seed(caller)

    assert {:ok, %{enabled: true}} =
             Efficiency.configure_schedule(caller, f.project.id,
               enabled: true,
               expected_revision: 0
             )

    types =
      Repo.all(
        from s in Scan,
          where: s.project_id == ^f.project.id and s.mode == "incremental",
          select: fragment("coalesce(?->>'type_id', 'ixway.tool_result_replay')", s.options)
      )

    assert Enum.sort(types) == [
             "ixway.retry_streak",
             "ixway.tool_definition_exposure",
             "ixway.tool_result_replay"
           ]
  end

  test "unknown types are refused before reading", %{caller: caller} do
    f = seed(caller)
    assert {:error, :unknown_type} = analyze(caller, f, type_id: "ixway.suspected_loop")

    assert {:error, :invalid_detector_config} =
             Efficiency.enqueue(caller, f.project.id, type_id: "ixway.suspected_loop")
  end

  test "a definition first sent after a key's early traffic still reaches its threshold", %{
    caller: caller
  } do
    # More requests than the bounded first look covers, none with a definition.
    early = seed(caller, tools: [], requests: 45, since: DateTime.add(DateTime.utc_now(), -600))

    late =
      seed(caller,
        project: early.project,
        key: early.key,
        tools: [EfficiencyFixtures.tool_definition("deploy")]
      )

    assert {:ok, snapshot} =
             Detector.detect(early.project.id,
               type_id: @type_id,
               since: early.since,
               until: late.until,
               paged: true,
               selection_since: late.since,
               request_limit: 1
             )

    # The page holds one request; the other three are its witnesses.
    assert [candidate] = snapshot.candidates
    assert Enum.sort(Enum.map(candidate.occurrences, & &1.request_id)) == Enum.sort(late.ids)
  end

  test "the overview lists definition findings without re-sent result figures", %{
    caller: caller
  } do
    f = seed(caller)
    assert {:ok, %{finding_ids: [_, _]}} = analyze(caller, f)
    assert {:ok, overview} = Efficiency.overview(caller, project_id: f.project.id)
    assert [_, _] = overview.examples
    assert Enum.all?(overview.examples, &(&1.type_id == @type_id and is_nil(&1.tokens)))
    assert overview.replay == nil
  end

  test "improvement prompts state unknown loading and omit attributable cost", %{caller: caller} do
    f = seed(caller)
    assert {:ok, %{finding_ids: [id | _]}} = analyze(caller, f)
    assert {:ok, prompt} = Efficiency.improvement_prompt(caller, :finding, id)
    assert prompt.type_id == @type_id
    assert prompt.text =~ "Provider loading of these definitions: unknown"
    assert prompt.text =~ "Observed same-name invocations in those sessions"
    refute prompt.text =~ "Estimated attributable input cost (USD)"

    replay = Prompts.for_definition(Efficiency.Catalog.replay())
    assert replay.type_id == "ixway.tool_result_replay"
  end

  defp drain(scan_id, guard \\ 20) do
    scan = Repo.get!(Scan, scan_id)

    if scan.status in ~w(pending running) and guard > 0 do
      job = %Oban.Job{
        args: %{"scan_id" => scan_id, "page_revision" => scan.revision},
        worker: inspect(Worker)
      }

      assert :ok = Worker.perform(job)
      drain(scan_id, guard - 1)
    end
  end
end
