defmodule Ixway.Observe.DeriveEmptyCandidatesTest do
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe
  alias Ixway.Observe.{Derive, Envelope, RequestRecord, ToolCall}
  alias Ixway.Observe.Extract.{Ephemeral, LabeledCall, LabeledRequestCall}
  alias Ixway.TreeCorpus

  setup do
    on_exit(fn -> Observe.sync() end)
    :ok
  end

  test "a user-only prompt derives without a historical content bridge join" do
    {:ok, key, _token} = Keys.create_key(%{name: "empty-candidates"})
    at = DateTime.utc_now()

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: at,
      completed_at: at,
      status: :ok,
      http_status: 200,
      stream: false,
      key: key,
      requested_model: "bridge-test-model",
      resolved_model: "bridge-test-model",
      backend_id: "bridge-backend",
      usage_override: %{"input_tokens" => 10, "output_tokens" => 5},
      session: %{id: nil, agent_id: nil, parent: nil, source: "generated"},
      request_body:
        Jason.encode!(%{
          "model" => "bridge-test-model",
          "messages" => [%{"role" => "user", "content" => "a one-shot question"}]
        }),
      response_body:
        Jason.encode!(%{
          "type" => "message",
          "role" => "assistant",
          "content" => [%{"type" => "text", "text" => "an answer"}],
          "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
        }),
      egress_path: :passthrough
    })

    Observe.sync()
    request = Repo.one!(RequestRecord)

    statements =
      record_queries(fn -> Derive.perform(%Oban.Job{args: %{"request_id" => request.id}}) end)

    refute Enum.any?(statements, fn query ->
             String.contains?(query, ~s("request_input_blocks")) and
               String.contains?(query, ~s("request_blocks"))
           end)

    derived = Repo.get!(RequestRecord, request.id)
    assert derived.derived_at
    assert derived.session_method == "opened"
  end

  test "unpaired session calls do not scan the complete eligible-turn set" do
    TreeCorpus.seed_and_derive()
    refute Repo.exists?(LabeledRequestCall)

    request_id =
      Repo.one!(
        from t in ToolCall,
          join: r in RequestRecord,
          on: r.derived_session_id == t.session_id,
          limit: 1,
          select: r.id
      )

    statements = record_queries(fn -> assert :ok = Ephemeral.pin_request_calls(request_id) end)

    refute Enum.any?(statements, fn query ->
             String.contains?(query, ~s("messages")) and
               String.contains?(query, ~s("labeled_request_calls"))
           end)

    refute Repo.exists?(LabeledCall)
  end

  defp record_queries(function) do
    recipient = self()
    handler = "empty-derive-candidates-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _, _, metadata, _ ->
        send(recipient, {:candidate_query, metadata[:query] || ""})
      end,
      nil
    )

    try do
      function.()
    after
      :telemetry.detach(handler)
    end

    collect([])
  end

  defp collect(queries) do
    receive do
      {:candidate_query, query} -> collect([query | queries])
    after
      0 -> queries
    end
  end
end
