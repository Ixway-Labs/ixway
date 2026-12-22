defmodule Ixway.Client.AnnotationsTest do
  use ExUnit.Case, async: true

  alias Ixway.Client.Annotations

  defmodule TestTransport do
    @behaviour Ixway.Client.Annotations.Transport

    @impl true
    def post(endpoint, credential, path, payload, test_pid) do
      send(test_pid, {:post, endpoint, credential, path, payload})
      :ok
    end
  end

  defmodule FailingTransport do
    @behaviour Ixway.Client.Annotations.Transport

    @impl true
    def post(_endpoint, _credential, _path, _payload, _options), do: {:error, :offline}
  end

  test "delivers a bounded batch serially and flushes deterministically" do
    assert {:ok, client} =
             Annotations.start_link(
               endpoint: "https://ixway.example/",
               credential: "ixt_secret",
               batch_size: 2,
               max_queue: 3,
               transport: {TestTransport, self()}
             )

    trace_id = String.duplicate("1", 32)

    assert :ok =
             Annotations.record_outcome(client,
               trace_id: trace_id,
               name: "ticket_resolved",
               value: true,
               eligible: true,
               source_kind: :business_system,
               rubric_name: "support-resolution",
               rubric_version: "1",
               idempotency_key: "ticket-42-resolved"
             )

    assert :ok =
             Annotations.record_feedback(client,
               trace_id: trace_id,
               name: "thumbs",
               label: "up",
               source_kind: :human,
               idempotency_key: "ticket-42-thumbs"
             )

    assert :ok = Annotations.flush(client)

    assert_receive {:post, "https://ixway.example", "ixt_secret", "/api/telemetry/outcomes",
                    outcome}

    assert outcome["trace_id"] == trace_id
    assert outcome["source_kind"] == "business_system"

    assert_receive {:post, "https://ixway.example", "ixt_secret", "/api/telemetry/feedback",
                    feedback}

    assert feedback["label"] == "up"
  end

  test "payload builders require an explicit trace ID when there is no active span" do
    options = [name: "review", idempotency_key: "review-1"]
    trace_id = String.duplicate("a", 32)

    for {build, fields} <- [
          {&Annotations.outcome_payload/1,
           [
             value: true,
             eligible: true,
             source_kind: :human,
             rubric_name: "review",
             rubric_version: "1"
           ]},
          {&Annotations.feedback_payload/1, [source_kind: :human]},
          {&Annotations.artifact_payload/1, [kind: "text"]}
        ] do
      assert {:error, :no_active_span} = build.(options ++ fields)
      assert {:ok, %{"trace_id" => ^trace_id}} = build.([trace_id: trace_id] ++ options ++ fields)
    end
  end

  test "validates payloads before they enter the queue" do
    assert {:ok, client} =
             Annotations.start_link(
               endpoint: "https://ixway.example",
               credential: "ixt_secret",
               transport: {TestTransport, self()}
             )

    assert {:error, {:trace_id, :invalid}} =
             Annotations.record_artifact(client,
               trace_id: "short",
               name: "transcript",
               kind: "text",
               idempotency_key: "artifact-1"
             )

    refute_receive {:post, _, _, _, _}
  end

  test "surfaces background delivery failures from flush" do
    assert {:ok, client} =
             Annotations.start_link(
               endpoint: "https://ixway.example",
               credential: "ixt_secret",
               batch_size: 1,
               transport: {FailingTransport, nil}
             )

    assert :ok =
             Annotations.record_feedback(client,
               trace_id: String.duplicate("2", 32),
               name: "review",
               source_kind: :human,
               idempotency_key: "review-1"
             )

    assert {:error, :offline} = Annotations.flush(client)
  end

  test "applies queue backpressure and redacts the credential from inspection" do
    assert {:ok, client} =
             Annotations.start_link(
               endpoint: "https://ixway.example",
               credential: "ixt_do_not_log",
               batch_size: 2,
               max_queue: 1,
               transport: {TestTransport, self()}
             )

    payload = [
      trace_id: String.duplicate("4", 32),
      name: "review",
      source_kind: :human,
      idempotency_key: "review-1"
    ]

    assert :ok = Annotations.record_feedback(client, payload)
    assert {:error, :queue_full} = Annotations.record_feedback(client, payload)
    refute inspect(:sys.get_state(client)) =~ "ixt_do_not_log"
  end

  test "requires explicit idempotency and rubric identity" do
    assert {:error, {:idempotency_key, :required}} =
             Annotations.outcome_payload(
               trace_id: String.duplicate("3", 32),
               name: "done",
               value: true,
               eligible: true,
               source_kind: :deterministic,
               rubric_name: "completion",
               rubric_version: "1"
             )

    assert {:error, {:rubric_name, :required}} =
             Annotations.outcome_payload(
               trace_id: String.duplicate("3", 32),
               name: "done",
               value: true,
               eligible: true,
               source_kind: :deterministic,
               rubric_version: "1",
               idempotency_key: "done-1"
             )
  end

  test "a scheduled flush delivers a partial batch and close drains the rest" do
    options = [
      endpoint: "https://ixway.example",
      credential: "test",
      transport: {TestTransport, self()},
      flush_interval: 10
    ]

    client = start_supervised!({Annotations, options}, restart: :temporary)
    artifact = [name: "summary", trace_id: String.duplicate("a", 32), kind: "text"]
    assert :ok = Annotations.record_artifact(client, artifact ++ [idempotency_key: "first"])

    assert_receive {:post, _, _, "/api/telemetry/artifacts", %{"idempotency_key" => "first"}},
                   1000

    assert :ok = Annotations.record_artifact(client, artifact ++ [idempotency_key: "second"])
    assert :ok = Annotations.close(client)
    assert_received {:post, _, _, _, %{"idempotency_key" => "second"}}
    refute Process.alive?(client)
  end

  test "invalid delivery options fail before the queue starts" do
    options = [endpoint: "https://ixway.example", credential: "test"]

    for {field, value, reason} <- [
          {:endpoint, "", :required},
          {:credential, nil, :required},
          {:batch_size, 0, :invalid},
          {:flush_interval, -1, :invalid},
          {:max_queue, 0, :invalid},
          {:transport, :invalid, :invalid}
        ] do
      assert {:error, {{^field, ^reason}, _child}} =
               start_supervised({Annotations, Keyword.put(options, field, value)})
    end
  end

  defmodule InterruptedTransport do
    @behaviour Ixway.Client.Annotations.Transport

    @impl true
    def post(_, _, _, _, :raise), do: raise("delivery interrupted")
    def post(_, _, _, _, :throw), do: throw(:offline)
    def post(_, _, _, _, :kill), do: Process.exit(self(), :kill)
  end

  test "a failed delivery settles waiters and the next flush starts clean" do
    for {mode, error} <- [
          raise: {:transport, "delivery interrupted"},
          throw: {:transport, {:throw, :offline}},
          kill: {:delivery_process, :killed}
        ] do
      options = [
        endpoint: "https://ixway.example",
        credential: "test",
        transport: {InterruptedTransport, mode}
      ]

      client = start_supervised!({Annotations, options}, id: mode, restart: :temporary)

      assert :ok =
               Annotations.record_artifact(client,
                 trace_id: String.duplicate("a", 32),
                 name: "summary",
                 kind: "text",
                 idempotency_key: "one"
               )

      assert {:error, ^error} = Annotations.flush(client)
      assert :ok = Annotations.close(client)
    end
  end
end
