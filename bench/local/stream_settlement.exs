Code.require_file("journey_samples.exs", __DIR__)
Code.require_file("stream_fixture.exs", __DIR__)

defmodule Ixway.LocalBench.StreamSettlement do
  @moduledoc false
  import Ecto.Query
  import ExUnit.Assertions
  import Ixway.LocalBench.JourneySamples

  alias Ixway.{MyUsageFixtures, Observe, Repo}
  alias Ixway.Gateway.Keys
  alias Ixway.Observe.{Accretion, CaptureBody, Derive, Envelope, RawCapture, RequestRecord}

  @stream_stages %{
    {"ixway_observe_writer_seconds", :ledger} => "stream ledger",
    {"ixway_observe_writer_seconds", :blocks} => "stream block storage",
    {"ixway_derive_stage_seconds", "predecessor_lookup"} => "stream predecessor lookup",
    {"ixway_derive_stage_seconds", "identity"} => "stream identity",
    {"ixway_observe_writer_seconds", :spend_rollups} => "stream spend rollups",
    {"ixway_derive_stage_seconds", "accretion"} => "stream accretion",
    {"ixway_derive_stage_seconds", "findings"} => "stream findings"
  }

  def run(report, pool) do
    pool_label = if pool == :committed, do: ", committed", else: ""
    {:ok, _} = Ixway.Operator.Settings.put("gateway.raw_capture", true)
    project = MyUsageFixtures.project()

    for capture <- [true, false] do
      {:ok, key, _} =
        Keys.create_key(%{
          name: "stream #{capture}",
          project_id: project.id,
          raw_capture: capture
        })

      last_trial = if pool == :committed and not capture, do: 40, else: 5

      for trial <- 0..last_trial, chunks <- chunk_counts(trial) do
        session = Ecto.UUID.generate()

        root = [
          %{role: "user", content: session <> String.duplicate(" prefix", 64)},
          %{role: "user", content: "Summarize the previous message."}
        ]

        shape = "#{chunks} deltas, capture #{capture}#{pool_label}"

        run = fn messages, input_tokens, label ->
          envelope = stream_envelope(key, session, messages, chunks, input_tokens)
          {id, thread} = measure_stream(envelope, capture, input_tokens, {report, trial, label})
          assert length(thread) == length(messages)
          {id, thread}
        end

        {root_id, root_thread} = run.(root, 7, shape)

        continuation =
          root ++
            [
              %{role: "assistant", content: String.duplicate("fixture", chunks)},
              %{role: "user", content: "Give me the next step."}
            ]

        {child_id, child_thread} = run.(continuation, 7 + chunks, shape <> ", continuation")
        assert Enum.take(child_thread, length(root_thread)) == root_thread

        assert Repo.one!(
                 from r in "gateway_requests",
                   where: r.id == ^Ecto.UUID.dump!(child_id),
                   select: type(r.thread_parent_id, Ecto.UUID)
               ) == root_id
      end
    end
  end

  defp chunk_counts(trial) when trial > 5, do: [256]
  defp chunk_counts(trial) when rem(trial, 2) == 0, do: [16, 256]
  defp chunk_counts(_trial), do: [256, 16]

  defp stream_envelope(key, session, messages, chunks, input_tokens) do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    %Envelope{
      key: key,
      request_ids: %{ours: id},
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: now,
      completed_at: now,
      session: %{id: session, source: "client_header"},
      status: :ok,
      http_status: 200,
      stream: true,
      backend_id: "fixture",
      requested_model: "fixture",
      resolved_model: "fixture",
      request_body: Jason.encode!(%{model: "fixture", max_tokens: 4096, messages: messages}),
      response_body:
        chunks
        |> Ixway.LocalBench.StreamFixture.events(input_tokens)
        |> Ixway.LocalBench.StreamFixture.wire()
    }
  end

  defp measure_stream(envelope, capture, input_tokens, {report, trial, shape}) do
    id = envelope.request_ids.ours

    before_stages = stream_stage_totals()

    {total_ns, {write_ns, drain}} =
      timed(fn ->
        {write_ns, :ok} =
          timed(fn ->
            Observe.emit(envelope)
            Observe.sync()
          end)

        {write_ns, Oban.drain_queue(queue: :derive)}
      end)

    after_stages = stream_stage_totals()
    assert %{success: n, failure: 0, snoozed: 0} = drain
    assert n > 0

    assert %{"input_tokens" => ^input_tokens, "output_tokens" => 3} =
             Repo.get!(RequestRecord, id).usage

    binary_id = Ecto.UUID.dump!(id)
    assert Repo.exists?(from r in "usage_receipts", where: r.id == ^binary_id)

    assert Repo.one!(
             from r in "gateway_requests", where: r.id == ^binary_id, select: r.derive_version
           ) == Derive.derive_version()

    thread = Enum.map(Accretion.thread_rows(id), & &1.id)

    stored = Repo.get_by(RawCapture, gateway_request_id: id)

    if capture do
      assert CaptureBody.response_body(stored) == envelope.response_body
      assert CaptureBody.request_body(stored) == envelope.request_body
    else
      assert is_nil(stored)
    end

    if trial > 0 do
      stages =
        for label <- Map.values(@stream_stages) do
          {prior_count, prior_us} = Map.get(before_stages, label, {0, 0})
          {count, us} = Map.fetch!(after_stages, label)
          assert count == prior_count + 1, "expected one #{label} observation for #{shape}"
          {"#{label} (#{shape})", [(us - prior_us) * 1_000]}
        end

      record_many(
        report,
        [
          {"stream store (#{shape})", [write_ns]},
          {"stream through derive (#{shape})", [total_ns]} | stages
        ],
        shape
      )
    end

    {id, thread}
  end

  # The isolated VM handles one stream at a time. Read production histograms
  # outside the timers so parallel Writer tasks and Oban workers are included.
  defp stream_stage_totals do
    for %{name: name, labels: [stage: stage], count: count, sum: seconds} <-
          Ixway.Metrics.snapshot(),
        label = @stream_stages[{name, stage}],
        into: %{} do
      {label, {count, round(seconds * 1_000_000)}}
    end
  end
end
