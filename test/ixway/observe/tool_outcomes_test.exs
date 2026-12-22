defmodule Ixway.Observe.ToolOutcomesTest do
  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.{Access, AccountsFixtures, CodexOtel, Efficiency, EfficiencyFixtures, Execution}
  alias Ixway.Execution.Span
  alias Ixway.Observe.{NestedToolCall, ToolCall, ToolCallOutcome, ToolCalls, ToolOutcomes}
  alias Ixway.Observe.ToolOutcomes.Worker
  alias IxwayWeb.Plugs.TelemetryIngest

  # The case that motivated ADR-0286: the program prints only the command's
  # output, so the wire never says the command failed.
  @program ~s|const r = await tools.exec_command({cmd:"python3 scripts/refresh_rates.py"});\ntext(r.output);\n|

  setup do
    caller = Access.scope(AccountsFixtures.user_fixture(%{role: "owner"}))

    {:ok, project} =
      Execution.create_project(%{name: "Codex", slug: "codex-#{Ecto.UUID.generate()}"})

    {:ok, _credential, token} = Execution.create_credential(project.id, %{name: "codex-otel"})
    %{caller: caller, project: project, token: token}
  end

  defp seed_programs(caller, project, calls) do
    user = %{"type" => "message", "role" => "user", "content" => "Refresh the rates."}

    EfficiencyFixtures.seed_responses(
      caller: caller,
      project: project,
      requests: length(calls),
      items: fn i ->
        calls
        |> Enum.take(i)
        |> Enum.flat_map(fn call_id ->
          [
            %{
              "type" => "custom_tool_call",
              "call_id" => call_id,
              "name" => "exec",
              "input" => @program
            },
            %{
              "type" => "custom_tool_call_output",
              "call_id" => call_id,
              "output" => [
                %{
                  "type" => "input_text",
                  "text" => "Script completed\nWall time 0.1 seconds\nOutput:\n"
                },
                %{"type" => "input_text", "text" => "Traceback (most recent call last)\n"}
              ]
            }
          ]
        end)
        |> then(&[user | &1])
      end
    )
  end

  # Codex's export for one call: its span tree and its tool-result record.
  defp export(model_call_id, n, fields \\ %{}) do
    trace = CodexOtel.trace_id()
    nested_call_id = "exec-00000000-0000-4000-8000-00000000000#{n}"

    {spans, log_span} =
      CodexOtel.code_mode_spans(trace, model_call_id, nested_call_id, "exec_command")

    record =
      CodexOtel.tool_result(
        trace,
        log_span,
        Map.merge(%{"call_id" => nested_call_id, "tool_result_seq" => n}, fields)
      )

    {spans, record}
  end

  defp post(path, body, token, content_type \\ "application/json") do
    conn(:post, path, body)
    |> put_req_header("x-ixway-telemetry-key", token)
    |> put_req_header("content-type", content_type)
    |> TelemetryIngest.call([])
  end

  defp state(model_call_id) do
    Repo.one!(
      from t in ToolCall,
        join: n in NestedToolCall,
        on: n.tool_call_id == t.id,
        where: t.tool_use_id == ^model_call_id,
        select: {t.is_error, n.tool_name, n.is_error}
    )
  end

  test "a failing command inside exec is an error once Codex reports it", %{
    caller: caller,
    project: project,
    token: token
  } do
    seed_programs(caller, project, ["call-1"])
    # Nothing the wire carried says whether the command failed.
    assert state("call-1") == {nil, "exec_command", nil}

    {spans, record} = export("call-1", 1)

    assert %{status: 200} = post("/v1/traces", CodexOtel.traces_json(spans), token)
    assert %{status: 200} = post("/v1/logs", CodexOtel.logs_json([record]), token)

    assert %{placed: 1, pending: 0} = ToolOutcomes.resolve(project.id)
    assert state("call-1") == {true, "exec_command", true}

    # The structure survives; identity, output and arguments were never stored.
    [outcome] = Repo.all(ToolCallOutcome)
    assert outcome.exit_code == 2 and outcome.parent_call_id == "call-1"
    assert outcome.nested_tool_call_id

    stored = inspect(outcome, limit: :infinity, printable_limit: :infinity)
    refute stored =~ "synthetic.person"
    refute stored =~ "SECRET-OUTPUT"
    refute stored =~ "refresh_rates"

    # Re-exports are idempotent.
    assert %{status: 200} = post("/v1/logs", CodexOtel.logs_json([record]), token)
    assert Repo.aggregate(ToolCallOutcome, :count) == 1
  end

  test "an MCP report keeps its server and transport origin, nothing past the port", %{
    token: token
  } do
    record =
      CodexOtel.tool_result(CodexOtel.trace_id(), CodexOtel.span_id(), %{
        "tool_name" => "query",
        "tool_namespace" => "mcp__ixway_demo",
        "mcp_server" => "ixway_demo",
        "mcp_server_origin" => "http://127.0.0.1:4000/api/mcp?key=secret"
      })

    assert %{status: 200} = post("/v1/logs", CodexOtel.logs_json([record]), token)

    assert [%{mcp: true, mcp_server: "ixway_demo", mcp_server_origin: "http://127.0.0.1:4000"}] =
             Repo.all(ToolCallOutcome)
  end

  test "a program whose calls start a new trace is still found (codex-cli 0.169)", %{
    caller: caller,
    project: project,
    token: token
  } do
    seed_programs(caller, project, ["call-1"])

    nested_call_id = "exec-00000000-0000-4000-8000-000000000001"

    {spans, log_trace, log_span} =
      CodexOtel.callback_spans(CodexOtel.trace_id(), "call-1", nested_call_id, "exec_command")

    record =
      CodexOtel.tool_result(log_trace, log_span, %{
        "call_id" => nested_call_id,
        "tool_result_seq" => 1
      })

    assert %{status: 200} = post("/v1/traces", CodexOtel.traces_json(spans), token)
    assert %{status: 200} = post("/v1/logs", CodexOtel.logs_json([record]), token)

    assert %{placed: 1, pending: 0} = ToolOutcomes.resolve(project.id)
    assert [%{parent_call_id: "call-1"}] = Repo.all(ToolCallOutcome)
    assert state("call-1") == {true, "exec_command", true}
  end

  test "logs, spans and the proxied requests may arrive in any order", %{
    caller: caller,
    project: project,
    token: token
  } do
    {spans, record} = export("call-1", 1, %{"output" => "Process exited with code 0\nOutput:\n"})

    # The log first: nothing places it yet, and it waits.
    assert %{status: 200} =
             post("/v1/logs", CodexOtel.logs_protobuf([record]), token, "application/x-protobuf")

    assert_enqueued(worker: Worker, args: %{"project_id" => project.id, "round" => 0})

    # A run that cannot place it looks again later, rather than giving up. (The
    # queued job is taken first, as a running one would be.)
    Repo.delete_all(Oban.Job)
    assert :ok = perform_job(Worker, %{"project_id" => project.id, "round" => 0})
    assert_enqueued(worker: Worker, args: %{"project_id" => project.id, "round" => 1})
    assert %{placed: 0, pending: 1} = ToolOutcomes.resolve(project.id)

    # Then the spans: placed, though no call carries that id yet.
    assert %{status: 200} = post("/v1/traces", CodexOtel.traces_json(spans), token)
    assert %{placed: 1, pending: 0} = ToolOutcomes.resolve(project.id)

    # Then the wire traffic: accretion settles the call with the report.
    seed_programs(caller, project, ["call-1"])
    assert state("call-1") == {false, "exec_command", false}
  end

  test "a report never reaches another project's calls", %{caller: caller, project: project} do
    seed_programs(caller, project, ["call-1"])

    {:ok, other} =
      Execution.create_project(%{name: "Other", slug: "other-#{Ecto.UUID.generate()}"})

    {:ok, _credential, other_token} = Execution.create_credential(other.id, %{name: "other"})
    {spans, record} = export("call-1", 1)

    assert %{status: 200} = post("/v1/traces", CodexOtel.traces_json(spans), other_token)
    assert %{status: 200} = post("/v1/logs", CodexOtel.logs_json([record]), other_token)
    assert %{placed: 1} = ToolOutcomes.resolve(other.id)

    assert state("call-1") == {nil, "exec_command", nil}
  end

  test "the receiver is authenticated, bounded and counts what it drops", %{token: token} do
    body = CodexOtel.logs_json([CodexOtel.other_event("codex.sse_event")])

    assert %{status: 401} =
             conn(:post, "/v1/logs", body)
             |> put_req_header("content-type", "application/json")
             |> TelemetryIngest.call([])

    assert %{status: 405} = conn(:get, "/v1/logs") |> TelemetryIngest.call([])
    assert %{status: 415} = post("/v1/logs", body, token, "text/plain")
    assert %{status: 400} = post("/v1/logs", "{nope", token)

    # Other events are accepted and dropped, never stored.
    assert %{status: 200, resp_body: "{}"} = post("/v1/logs", body, token)
    assert Repo.aggregate(ToolCallOutcome, :count) == 0

    trace = CodexOtel.trace_id()
    malformed = CodexOtel.tool_result(trace, CodexOtel.span_id(), %{"call_id" => ""})

    assert %{status: 200, resp_body: response} =
             post("/v1/logs", CodexOtel.logs_json([malformed]), token)

    assert %{"partialSuccess" => %{"rejectedLogRecords" => "1"}} = Jason.decode!(response)
  end

  test "the span attributes that place a call survive detail sampling", %{
    project: project,
    token: token
  } do
    project |> Ecto.Changeset.change(detail_sample_rate: 0.0) |> Repo.update!()
    {spans, _record} = export("call-1", 1)
    assert %{status: 200} = post("/v1/traces", CodexOtel.traces_json(spans), token)

    tool_spans =
      Repo.all(
        from s in Span, where: s.project_id == ^project.id and s.name in ["exec", "exec_command"]
      )

    assert length(tool_spans) == 2

    for span <- tool_spans do
      assert span.attributes["call_id"]
      assert span.attributes["tool_source"]
    end
  end

  describe "a direct (non-code-mode) call" do
    defp seed_direct(caller, project, output) do
      EfficiencyFixtures.seed_responses(
        caller: caller,
        project: project,
        requests: 1,
        items: fn _i ->
          [
            %{"type" => "message", "role" => "user", "content" => "Refresh the rates."},
            %{
              "type" => "function_call",
              "call_id" => "call-direct",
              "name" => "exec_command",
              "arguments" => ~s({"cmd":"python3 scripts/refresh_rates.py"})
            },
            %{"type" => "function_call_output", "call_id" => "call-direct", "output" => output}
          ]
        end
      )
    end

    defp report_direct(token, project, fields) do
      trace = CodexOtel.trace_id()
      {spans, log_span} = CodexOtel.direct_spans(trace, "call-direct", "exec_command")
      record = CodexOtel.tool_result(trace, log_span, Map.put(fields, "call_id", "call-direct"))

      assert %{status: 200} = post("/v1/traces", CodexOtel.traces_json(spans), token)
      assert %{status: 200} = post("/v1/logs", CodexOtel.logs_json([record]), token)
      assert %{placed: 1, pending: 0} = ToolOutcomes.resolve(project.id)
    end

    defp direct_call do
      [call] = Repo.all(from t in ToolCall, where: t.tool_use_id == "call-direct")
      [listed] = call.session_id |> ToolCalls.for_session()
      {call, listed}
    end

    test "fills an outcome the wire did not state, and says where it came from", %{
      caller: caller,
      project: project,
      token: token
    } do
      seed_direct(caller, project, "rates refreshed?")
      assert {%{is_error: nil}, _listed} = direct_call()

      report_direct(token, project, %{})

      assert {%{is_error: true, error_source: "telemetry", reported_error: true}, listed} =
               direct_call()

      assert listed.reported == %{
               exit_code: 2,
               success: true,
               duration_ms: 91,
               output_truncated: false
             }
    end

    test "never overrides what the wire stated, and keeps the disagreement", %{
      caller: caller,
      project: project,
      token: token
    } do
      seed_direct(caller, project, "Exit code: 0\nWall time: 0.1 seconds\nOutput:\nok\n")
      report_direct(token, project, %{})

      assert {%{is_error: false, error_source: nil, reported_error: true}, listed} =
               direct_call()

      assert listed.reported.exit_code == 2
    end

    test "a report that arrives first fills the call once the wire is silent on it", %{
      caller: caller,
      project: project,
      token: token
    } do
      report_direct(token, project, %{"duration_ms" => "12"})
      seed_direct(caller, project, "rates refreshed?")

      assert {%{is_error: true, error_source: "telemetry"}, %{reported: %{duration_ms: 12}}} =
               direct_call()
    end
  end

  test "three reported failures of one nested command are a retry streak", %{
    caller: caller,
    project: project,
    token: token
  } do
    f = seed_programs(caller, project, ["call-1", "call-2", "call-3"])

    {spans, records} =
      for {call, n} <- Enum.with_index(["call-1", "call-2", "call-3"], 1), reduce: {[], []} do
        {spans, records} ->
          {more, record} = export(call, n)
          {spans ++ more, [record | records]}
      end

    assert %{status: 200} = post("/v1/traces", CodexOtel.traces_json(spans), token)
    assert %{status: 200} = post("/v1/logs", CodexOtel.logs_json(records), token)
    assert %{placed: 3} = ToolOutcomes.resolve(project.id)

    assert {:ok, %{finding_ids: [id]}} =
             Efficiency.analyze(caller, f.project.id,
               type_id: "ixway.retry_streak",
               since: f.since,
               until: f.until
             )

    assert {:ok, detail} = Efficiency.get(caller, id)
    assert detail.finding.metrics["tool_names"] == ["exec_command"]
    assert detail.finding.metrics["failed_attempts"] == 3
  end
end
