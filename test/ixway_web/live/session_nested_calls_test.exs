defmodule IxwayWeb.SessionNestedCallsTest do
  @moduledoc """
  The session view lists the calls a Codex code-mode `exec` program made
  (ADR-0285), with each one's outcome and where it came from (ADR-0286).
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.{Access, AccountsFixtures, CodexOtel, EfficiencyFixtures, Execution}
  alias Ixway.Observe.{ToolCall, ToolOutcomes}
  alias Ixway.Repo
  alias IxwayWeb.Plugs.TelemetryIngest

  # Printed its result object: the program's own output says it succeeded.
  @printed ~s|const r = await tools.exec_command({cmd:"make check"});\ntext(JSON.stringify(r));\n|
  # Printed only the command's output: the wire cannot say how it went.
  @quiet ~s|const r = await tools.exec_command({cmd:"python3 scripts/refresh_rates.py"});\ntext(r.output);\n|

  setup %{conn: conn} do
    user = AccountsFixtures.user_fixture(%{role: "owner"})

    {:ok, project} =
      Execution.create_project(%{name: "Codex", slug: "codex-#{Ecto.UUID.generate()}"})

    {:ok, _credential, token} = Execution.create_credential(project.id, %{name: "codex-otel"})

    %{
      conn: log_in_user(conn, user),
      caller: Access.scope(user),
      project: project,
      token: token
    }
  end

  defp script(body),
    do: [
      %{"type" => "input_text", "text" => "Script completed\nWall time 0.1 seconds\nOutput:\n"},
      %{"type" => "input_text", "text" => body}
    ]

  defp seed(caller, project) do
    user = %{"type" => "message", "role" => "user", "content" => "Check, then refresh."}

    calls = [
      {"call-ok", @printed, ~s|{"chunk_id":"a","exit_code":0,"output":"ok"}|},
      {"call-failed", @quiet, "Traceback (most recent call last)\n"},
      {"call-unknown", @quiet, "Traceback (most recent call last)\n"}
    ]

    EfficiencyFixtures.seed_responses(
      caller: caller,
      project: project,
      requests: 1,
      items: fn _i ->
        [
          user
          | Enum.flat_map(calls, fn {id, program, output} ->
              [
                %{
                  "type" => "custom_tool_call",
                  "call_id" => id,
                  "name" => "exec",
                  "input" => program
                },
                %{
                  "type" => "custom_tool_call_output",
                  "call_id" => id,
                  "output" => script(output)
                }
              ]
            end)
        ]
      end
    )

    Repo.one!(from t in ToolCall, where: t.tool_use_id == "call-ok", select: t.session_id)
  end

  # Codex's report that the second program's command exited 2.
  defp report_failure(token, project) do
    trace = CodexOtel.trace_id()
    nested = "exec-00000000-0000-4000-8000-000000000001"

    {spans, log_span} =
      CodexOtel.code_mode_spans(trace, "call-failed", nested, "exec_command")

    record = CodexOtel.tool_result(trace, log_span, %{"call_id" => nested})

    # Codex also reports the program itself: it ran, with no exit code.
    program =
      CodexOtel.tool_result(trace, hd(spans)["spanId"], %{
        "call_id" => "call-failed",
        "tool_name" => "exec",
        "duration_ms" => "135",
        "output" => "Script completed",
        "tool_result_seq" => 2
      })

    for {path, body} <- [
          {"/v1/traces", CodexOtel.traces_json(spans)},
          {"/v1/logs", CodexOtel.logs_json([record, program])}
        ] do
      assert %{status: 200} =
               Plug.Test.conn(:post, path, body)
               |> Plug.Conn.put_req_header("x-ixway-telemetry-key", token)
               |> Plug.Conn.put_req_header("content-type", "application/json")
               |> TelemetryIngest.call([])
    end

    assert %{placed: 2} = ToolOutcomes.resolve(project.id)
  end

  defp call_id(use_id),
    do: Repo.one!(from t in ToolCall, where: t.tool_use_id == ^use_id, select: t.id)

  test "an exec row's detail lists its program's calls with their outcomes", %{
    conn: conn,
    caller: caller,
    project: project,
    token: token
  } do
    session_id = seed(caller, project)
    report_failure(token, project)

    {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

    for {use_id, outcome, detail, program_outcome} <- [
          {"call-ok", "ok", "printed by the program", "from its calls"},
          {"call-failed", "error", "reported by the harness",
           "from its calls · program ran in 135ms"},
          {"call-unknown", "unknown", nil, "no call reported an outcome"}
        ] do
      id = call_id(use_id)

      # The scan line names the row by the call its program made, and says
      # the wire tool that carried it.
      assert has_element?(view, "#tool-calls-row-#{id}", "exec_command")
      assert has_element?(view, "#tool-via-#{id}", "via exec")

      view |> element("#tool-calls-row-#{id} button[data-row-link]") |> render_click()
      program = "#call-detail-#{id}-program"

      assert has_element?(view, "#{program} li", "exec_command")
      assert has_element?(view, "#call-detail-#{id}-program-outcome", program_outcome)
      refute has_element?(view, "#call-detail-#{id}-reported")
      # Only a failure is a badge; success and an unstated outcome are named
      # on hover, and stay distinct (ADR-0285).
      case outcome do
        "error" ->
          assert has_element?(view, "#{program} li .badge", "error")
          assert has_element?(view, "#{program} li", "exit 2")
          assert has_element?(view, "#{program} li", "91ms")
          refute render(view) =~ "refresh_rates.py"

        "ok" ->
          assert has_element?(view, ~s(#{program} li span[title="Succeeded"]))

        "unknown" ->
          assert has_element?(view, ~s(#{program} li span[title^="A result came back"]))
      end

      if detail,
        do: assert(has_element?(view, "#{program} li", detail)),
        else: refute(has_element?(view, "#{program} li", "printed by"))
    end

    refute render(view) =~ "harness reported ran"
  end
end
