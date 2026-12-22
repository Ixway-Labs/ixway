defmodule Ixway.Efficiency.RetryStreakTest do
  use Ixway.DataCase, async: false

  alias Ixway.{Access, AccountsFixtures, Efficiency, EfficiencyFixtures}
  alias Ixway.Efficiency.{Finding, Issue, Occurrence, Scan, Worker}
  alias Ixway.Observe.{NestedToolCall, ToolCall, ToolCalls}

  @type_id "ixway.retry_streak"

  setup do
    user = AccountsFixtures.user_fixture(%{role: "owner"})
    %{caller: Access.scope(user)}
  end

  defp failed(input, result \\ "error: mix.lock is missing"),
    do: %{tool: "Bash", input: input, error: true, result: result}

  defp succeeded(input), do: %{tool: "Bash", input: input, error: false, result: "ok"}

  defp build, do: %{"command" => "mix compile", "description" => "Build"}

  defp seed(caller, attempts, opts \\ []),
    do:
      EfficiencyFixtures.seed_attempts(Keyword.merge([caller: caller, attempts: attempts], opts))

  defp analyze(caller, f, opts \\ []),
    do:
      Efficiency.analyze(
        caller,
        f.project.id,
        Keyword.merge([type_id: @type_id, since: f.since, until: f.until], opts)
      )

  test "an identical input failing three times is one finding without cost claims", %{
    caller: caller
  } do
    f = seed(caller, [failed(build()), failed(build()), failed(build())])
    assert {:ok, %{finding_ids: [id]}} = analyze(caller, f)

    finding = Repo.get!(Finding, id)
    assert finding.type_id == @type_id
    assert finding.grouping_version == "retry-operation-group.v1"
    assert Repo.aggregate(from(o in Occurrence, where: o.finding_id == ^id), :count) == 3

    assert {:ok, detail} = Efficiency.get(caller, id)
    assert detail.finding.title == "Same tool call failed repeatedly"
    assert detail.finding.metrics["failed_attempts"] == 3
    assert detail.finding.metrics["distinct_error_results"] == 1
    assert detail.finding.metrics["operations_since_succeeded"] == 0
    assert detail.finding.metrics["tool_names"] == ["Bash"]
    assert detail.finding.metrics["avoidable_cost_usd"] == nil
    refute Map.has_key?(detail.finding.metrics, "estimated_attributable_input_cost_usd")

    [issue] = Repo.all(from i in Issue, where: i.type_id == @type_id)
    assert issue.recommendation_key == "review_repeated_tool_failures.v1"
  end

  test "different errors for one input are still one operation", %{caller: caller} do
    f =
      seed(caller, [
        failed(build(), "error: timeout"),
        failed(build(), "error: mix.lock is missing"),
        failed(build(), "error: timeout")
      ])

    assert {:ok, %{finding_ids: [id]}} = analyze(caller, f)
    assert {:ok, detail} = Efficiency.get(caller, id)
    assert detail.finding.metrics["distinct_error_results"] == 2
  end

  test "revised inputs are recovery, not retries", %{caller: caller} do
    f =
      seed(caller, [
        failed(%{"command" => "mix compile"}),
        failed(%{"command" => "mix deps.get && mix compile"}),
        failed(%{"command" => "MIX_ENV=test mix compile"})
      ])

    assert {:ok, %{finding_ids: []}} = analyze(caller, f)
  end

  test "an observed success with the same input excludes the operation", %{caller: caller} do
    f = seed(caller, [failed(build()), failed(build()), failed(build()), succeeded(build())])
    assert {:ok, %{finding_ids: []}} = analyze(caller, f)
  end

  test "the attempt threshold is a setting", %{caller: caller} do
    f = seed(caller, [failed(build()), failed(build())])
    assert {:ok, %{finding_ids: []}} = analyze(caller, f)
    assert {:ok, %{finding_ids: [_]}} = analyze(caller, f, min_failed_attempts: 2)
    assert {:error, :invalid_detector_config} = analyze(caller, f, min_failed_attempts: 1)
  end

  test "excluded tools are not considered", %{caller: caller} do
    f = seed(caller, [failed(build()), failed(build()), failed(build())])
    assert {:ok, %{finding_ids: []}} = analyze(caller, f, excluded_tools: ["Bash"])
  end

  test "a call without an input digest abstains", %{caller: caller} do
    f = seed(caller, [failed(build()), failed(build()), failed(build())])
    Repo.update_all(ToolCall, set: [input_sha256: nil])
    assert {:ok, %{finding_ids: []}} = analyze(caller, f)
  end

  test "input digests ignore key order and the per-call id" do
    a =
      ToolCalls.extract("tool_use", %{
        "id" => "a",
        "name" => "Bash",
        "input" => %{"x" => 1, "y" => [%{"b" => 2, "a" => 1}]}
      })

    b =
      ToolCalls.extract("tool_use", %{
        "id" => "b",
        "name" => "Bash",
        "input" => %{"y" => [%{"a" => 1, "b" => 2}], "x" => 1}
      })

    c = ToolCalls.extract("tool_use", %{"id" => "c", "name" => "Bash", "input" => %{"x" => 2}})

    assert a.input_sha256 == b.input_sha256
    refute a.input_sha256 == c.input_sha256
    assert ToolCalls.extract("tool_use", %{"id" => "d", "name" => "Bash"}).input_sha256 == nil

    ok = ToolCalls.extract("tool_result", %{"tool_use_id" => "a", "content" => "same"})
    again = ToolCalls.extract("tool_result", %{"tool_use_id" => "b", "content" => "same"})
    assert ok.result_sha256 == again.result_sha256
  end

  test "the backfill restores the digests accretion writes", %{caller: caller} do
    seed(caller, [failed(build()), failed(build()), failed(build())])
    written = Repo.all(from t in ToolCall, select: {t.id, t.input_sha256, t.result_sha256})
    assert Enum.all?(written, fn {_, input, result} -> is_binary(input) and is_binary(result) end)

    Repo.update_all(ToolCall, set: [input_sha256: nil, result_sha256: nil])
    assert %{visited: 3, inputs: 3, results: 3} = ToolCalls.backfill_digests(10, true)
    assert Repo.aggregate(from(t in ToolCall, where: is_nil(t.input_sha256)), :count) == 3

    assert %{visited: 3, inputs: 3, results: 3} = ToolCalls.backfill_digests(10)

    assert Repo.all(from t in ToolCall, select: {t.id, t.input_sha256, t.result_sha256})
           |> Enum.sort() ==
             Enum.sort(written)

    assert %{visited: 0} = ToolCalls.backfill_digests(10)
  end

  test "manual paged scans persist the same finding", %{caller: caller} do
    f = seed(caller, [failed(build()), failed(build()), failed(build())])

    assert {:ok, job} =
             Efficiency.enqueue(caller, f.project.id,
               type_id: @type_id,
               since: f.since,
               until: f.until,
               request_limit: 1
             )

    scan = Repo.get!(Scan, job.args["scan_id"])
    assert scan.options["min_failed_attempts"] == 3
    drain(scan.id)

    assert %Scan{status: "complete"} = Repo.get!(Scan, scan.id)
    assert [finding] = Repo.all(from x in Finding, where: x.type_id == @type_id)
    assert Repo.aggregate(from(o in Occurrence, where: o.finding_id == ^finding.id), :count) == 3
  end

  test "improvement prompts count attempts and attribute no cost", %{caller: caller} do
    f = seed(caller, [failed(build()), failed(build()), failed(build())])
    assert {:ok, %{finding_ids: [id]}} = analyze(caller, f)
    assert {:ok, prompt} = Efficiency.improvement_prompt(caller, :finding, id)
    assert prompt.text =~ "Failed attempts with an identical input: 3"
    refute prompt.text =~ "Estimated attributable input cost (USD)"
  end

  describe "Codex code-mode programs (ADR-0285)" do
    # The observed shape: the agent reran one command through `exec`, the
    # wire call's name is `exec` every time, and only the printed result says
    # it failed.
    @refresh ~s|const r = await tools.exec_command({cmd:"python3 scripts/refresh_rates.py"});\ntext(JSON.stringify(r));\n|

    defp program_attempts(caller, outputs) do
      user = %{"type" => "message", "role" => "user", "content" => "Refresh the rates."}

      EfficiencyFixtures.seed_responses(
        caller: caller,
        requests: length(outputs),
        items: fn i ->
          outputs
          |> Enum.take(i)
          |> Enum.with_index(1)
          |> Enum.flat_map(fn {output, n} ->
            [
              %{
                "type" => "custom_tool_call",
                "call_id" => "call-#{n}",
                "name" => "exec",
                "input" => @refresh
              },
              %{
                "type" => "custom_tool_call_output",
                "call_id" => "call-#{n}",
                "output" => [
                  %{
                    "type" => "input_text",
                    "text" => "Script completed\nWall time 0.1 seconds\nOutput:\n"
                  },
                  %{"type" => "input_text", "text" => output}
                ]
              }
            ]
          end)
          |> then(&[user | &1])
        end
      )
    end

    defp exit_with(code),
      do: ~s|{"chunk_id":"c","exit_code":#{code},"output":"Traceback: rates.csv missing"}|

    test "an identical nested command failing three times is a finding on the command", %{
      caller: caller
    } do
      f = program_attempts(caller, [exit_with(2), exit_with(2), exit_with(2)])
      assert {:ok, %{finding_ids: [id]}} = analyze(caller, f)

      assert {:ok, detail} = Efficiency.get(caller, id)
      assert detail.finding.metrics["failed_attempts"] == 3
      assert detail.finding.metrics["tool_names"] == ["exec_command"]

      # The `exec` wire calls are not a second, program-level streak.
      assert detail.finding.metrics["operations"] == 1

      # The operation is the command, digested as a direct call would be.
      command =
        ToolCalls.input_sha256(%{"input" => %{"cmd" => "python3 scripts/refresh_rates.py"}})

      assert Repo.all(
               from n in NestedToolCall, distinct: true, select: {n.input_sha256, n.is_error}
             ) == [{command, true}]
    end

    test "a program that printed only the command's output abstains", %{caller: caller} do
      f = program_attempts(caller, List.duplicate("Traceback: rates.csv missing", 3))
      assert {:ok, %{finding_ids: []}} = analyze(caller, f)
    end

    test "a later success of the nested command is recovery", %{caller: caller} do
      f = program_attempts(caller, [exit_with(2), exit_with(2), exit_with(2), exit_with(0)])
      assert {:ok, %{finding_ids: []}} = analyze(caller, f)
    end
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
