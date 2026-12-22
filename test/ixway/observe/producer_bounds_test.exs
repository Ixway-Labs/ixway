defmodule Ixway.Observe.ProducerBoundsTest do
  # Overrides the pipeline's queue watermarks via the application env — cannot
  # run async. The policy is exercised by driving the GenStage callback
  # directly with crafted states: the running pipeline's processors would
  # otherwise drain the queue faster than a test can fill it.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Ixway.Observe.{Envelope, Progress, Writer}
  alias Ixway.Observe.Pipeline.Producer

  setup do
    original = Application.get_env(:ixway, Ixway.Observe.Pipeline, [])
    on_exit(fn -> Application.put_env(:ixway, Ixway.Observe.Pipeline, original) end)
    %{original: original}
  end

  defp envelope(body_bytes) do
    %Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      status: :ok,
      request_body: :binary.copy("r", body_bytes),
      response_body: :binary.copy("s", body_bytes),
      chunk_timings: [[0, 1]]
    }
  end

  defp state(size, bytes) do
    %{queue: :queue.new(), size: size, bytes: bytes, demand: 0}
  end

  defp limits(overrides) do
    base = [
      degrade_queue_envelopes: 10,
      degrade_queue_bytes: 1_000_000,
      max_queue_envelopes: 20,
      max_queue_bytes: 2_000_000
    ]

    Application.put_env(:ixway, Ixway.Observe.Pipeline, Keyword.merge(base, overrides))
  end

  test "below the watermarks the envelope queues intact" do
    limits([])

    {:noreply, [], state} = Producer.handle_cast({:push, envelope(10)}, state(0, 0))

    assert state.size == 1
    assert state.bytes == 20
    {{:value, {queued, 20}}, _rest} = :queue.out(state.queue)
    assert queued.request_body == :binary.copy("r", 10)
    assert queued.session == nil
  end

  test "above the degrade watermark the request body and timings are stripped, billing kept" do
    limits(degrade_queue_envelopes: 1)

    {:noreply, [], state} = Producer.handle_cast({:push, envelope(10)}, state(1, 20))

    assert state.size == 2
    {{:value, {queued, bytes}}, _rest} = :queue.out(state.queue)
    assert queued.request_body == nil
    assert queued.chunk_timings == []
    # Usage lives in the response body; it must survive the degrade.
    assert queued.response_body == :binary.copy("s", 10)
    assert bytes == 10
    # Settlement writes this to the row, so its missing blocks read as shed.
    assert queued.session == %{request_body_shed: true}
  end

  test "the byte watermark degrades too, independent of envelope count" do
    limits(degrade_queue_bytes: 100)

    {:noreply, [], state} = Producer.handle_cast({:push, envelope(60)}, state(1, 90))

    {{:value, {queued, _bytes}}, _rest} = :queue.out(state.queue)
    assert queued.request_body == nil
    assert queued.session.request_body_shed
  end

  test "above the drop watermark the envelope is dropped and counted settled" do
    limits(max_queue_envelopes: 2)

    # In production `push/1` bumps the accepted counter before casting; the
    # drop's settle balances it. Driving the callback directly must do the
    # same, or this test leaves settled ahead of accepted globally and every
    # later Observe.sync/0 in the suite returns before the pipeline drains.
    Progress.accept()
    settled_before = Progress.settled()

    {:noreply, [], state} = Producer.handle_cast({:push, envelope(10)}, state(2, 40))

    assert state.size == 2
    assert state.bytes == 40

    # Writer.failed/1 is a cast; flush it so the settled counter moved — a
    # drop that skips the counter turns Observe.sync/0 into a hang.
    _ = :sys.get_state(Writer)
    assert Progress.settled() == settled_before + 1
  end

  test "envelopes still queued when the producer stops are reported dropped, never lost silently" do
    test = self()
    handler = "producer-shutdown-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ixway, :observe, :envelope_dropped],
      fn _event, measurements, metadata, _config ->
        send(test, {:dropped, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    limits([])

    # Accepted as `push/1` would, so the drop's settle balances the counters.
    Progress.accept()
    Progress.accept()
    settled_before = Progress.settled()

    {:noreply, [], state} = Producer.handle_cast({:push, envelope(10)}, state(0, 0))
    {:noreply, [], state} = Producer.handle_cast({:push, envelope(10)}, state)

    log = capture_log(fn -> Producer.terminate(:shutdown, state) end)

    assert_received {:dropped, %{count: 2}, %{reason: :shutdown}}
    assert log =~ "2 settlements"

    _ = :sys.get_state(Writer)
    assert Progress.settled() == settled_before + 2

    # A state that never attached the observe handler must not detach the
    # running pipeline's: that would stop every later settlement reaching it.
    assert Producer.telemetry_handler_id() in Enum.map(
             :telemetry.list_handlers(Ixway.Observe.event()),
             & &1.id
           )
  end
end
