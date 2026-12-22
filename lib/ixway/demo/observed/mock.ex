defmodule Ixway.Demo.Observed.Mock do
  @moduledoc """
  Offline protocol stimulus, never a job tool or extraction backend.

  Authored model/tool-call requests exercise actual native tool execution. The
  OpenAI response used for analysis is explicitly a protocol fixture; normal
  Ixway digest construction, parsing, provenance and worker writes still run.
  No live-model competence or summary accuracy is claimed by this rehearsal.
  """
  @behaviour Plug
  import Plug.Conn
  @impl true
  def init(opts), do: opts
  @impl true
  def call(conn, state: state) do
    case read_body(conn, length: 262_144) do
      {:ok, bytes, advanced} ->
        case Jason.decode(bytes) do
          {:ok, body} -> respond(advanced, body, state)
          _ -> send_resp(advanced, 400, "invalid mock input")
        end

      {:more, _, advanced} ->
        send_resp(advanced, 413, "too large")

      {:error, _} ->
        send_resp(conn, 400, "read failed")
    end
  end

  defp respond(conn, body, state) do
    lane = if body["model"] == "harbor-analysis", do: "analysis", else: job(body)

    index =
      Agent.get_and_update(state, fn data ->
        index = Map.get(data.steps, lane, 0)

        hit = %{
          lane: lane,
          bytes: byte_size(Jason.encode!(body)),
          tools: Enum.count(body["messages"] || [], &(&1["role"] == "tool"))
        }

        {index, %{data | steps: Map.put(data.steps, lane, index + 1), hits: data.hits ++ [hit]}}
      end)

    action = action(lane, index)

    message =
      case action do
        {:tool, name, args} ->
          %{
            role: "assistant",
            content: nil,
            tool_calls: [
              %{
                id: "call_#{lane}_#{index}",
                type: "function",
                function: %{name: name, arguments: Jason.encode!(args)}
              }
            ]
          }

        {:text, text} ->
          %{role: "assistant", content: text}
      end

    finish = if match?({:tool, _, _}, action), do: "tool_calls", else: "stop"

    common = %{
      id: "mock_#{lane}_#{index}",
      model: body["model"],
      created: System.system_time(:second)
    }

    if body["stream"] do
      delta = streaming_delta(message)

      frames = [
        Map.merge(common, %{
          object: "chat.completion.chunk",
          choices: [%{index: 0, delta: delta, finish_reason: nil}]
        }),
        Map.merge(common, %{
          object: "chat.completion.chunk",
          choices: [%{index: 0, delta: %{}, finish_reason: finish}],
          usage: %{prompt_tokens: 120, completion_tokens: 40, total_tokens: 160}
        })
      ]

      wire =
        Enum.map_join(frames, "", &("data: " <> Jason.encode!(&1) <> "\n\n")) <>
          "data: [DONE]\n\n"

      conn |> put_resp_content_type("text/event-stream") |> send_resp(200, wire)
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        200,
        Jason.encode!(
          Map.merge(common, %{
            object: "chat.completion",
            choices: [%{index: 0, message: message, finish_reason: finish}],
            usage: %{prompt_tokens: 120, completion_tokens: 40, total_tokens: 160}
          })
        )
      )
    end
  end

  defp streaming_delta(%{tool_calls: calls} = message),
    do: %{message | tool_calls: Enum.map(calls, &Map.put(&1, :index, 0))}

  defp streaming_delta(message), do: message

  defp job(body) do
    text = Jason.encode!(body["messages"])
    if String.contains?(text, "Job H02:"), do: "H02", else: "H01"
  end

  defp action("analysis", _),
    do:
      {:text,
       Jason.encode!(%{
         summary: "Offline protocol response; inspect actual retained tool evidence",
         activity: "analyze",
         domain: "software",
         keywords: ["harbor"],
         work_products: []
       })}

  defp action("H01", 0), do: {:tool, "read", %{"path" => "harbor/sources/tickets.json"}}

  defp action("H01", 1),
    do:
      {:tool, "write",
       %{
         "path" => "outputs/evidence-index.md",
         "content" =>
           "# Harbor report index\n\nOffline model stimulus; findings require live review.\nT401 mail/401 a01 sch01 reported duplicate.\nT402 portal/402 a01 sch01 repeats T401; separate contact.\nT403 mail/403 a02 sch03 reported duplicate.\nT404 portal/404 a03 sch04 readiness question, no observed duplicate.\nT405 mail/405 a01 sch02 ordinary-date control.\nFive source rows, three distinct accounts; two accounts report duplicates.\n"
       }}

  defp action("H02", 0), do: {:tool, "read", %{"path" => "inputs/H01/outputs/evidence-index.md"}}

  defp action("H02", 1),
    do: {:tool, "write", %{"path" => "outputs/reproduction.py", "content" => reproduction()}}

  defp action("H02", 2), do: {:tool, "harbor_command", %{"name" => "support_reproduction"}}

  defp action("H02", 3),
    do:
      {:tool, "write",
       %{
         "path" => "outputs/ticket-brief.md",
         "content" =>
           "# Harbor reproduction\n\nThe H01 index separates T401/T402 contacts at a01 from T403 at a02 and the T404 question. Reproduction runs the public API for sch01 on November 1. Retained command output is the evidence; a nonzero exit preserves the baseline defect. No fix or deployment is claimed.\n"
       }}

  defp action(_, _),
    do: {:text, "Submitted local artifacts for independent verification. No deployment occurred."}

  @doc "Returns the offline support reproduction script used by the mock workload."
  @spec reproduction() :: String.t()
  def reproduction do
    """
    import importlib.util, json
    from pathlib import Path
    spec = importlib.util.spec_from_file_location('harbor_api', 'harbor/api.py')
    api = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(api)
    index = Path('inputs/H01/outputs/evidence-index.md').read_text()
    assert 'T401' in index and 'T402' in index and 'T403' in index
    with api.connect('outputs/reproduction.sqlite') as db:
        try:
            api.create(db, {'id':'sch01','account':'a01','zone':'America/New_York','local_time':'01:30','cadence':'daily'})
        except api.sqlite3.IntegrityError:
            pass
        api.run(db, '2026-11-01T00:00Z', '2026-11-02T00:00Z')
        rows = [dict(row) for row in db.execute('SELECT * FROM deliveries')]
    Path('outputs/reproduction-result.json').write_text(json.dumps(rows))
    print(json.dumps({'source':'H01/T401+T402', 'deliveries':rows, 'expected_count':1, 'actual_count':len(rows)}))
    raise SystemExit(0 if len(rows) == 1 else 1)
    """
  end
end
