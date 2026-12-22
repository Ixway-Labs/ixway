defmodule Ixway.Observe.DisplacementTest do
  @moduledoc """
  The displacement retrospective renders from recorded data only.

  The property worth defending is not that the estimator is clever — it is
  that it does not manufacture a number. A backend under no contention has to
  come out at approximately nothing, which is precisely what a per-level
  clamp at zero would prevent, and a backend with no uncontended baseline has
  to say so rather than report a total.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe
  alias Ixway.Observe.{Displacement, Envelope}

  setup do
    on_exit(fn -> Observe.sync() end)
    :ok
  end

  # TTFT is written as the gap between `requested_at` and `first_byte_at`, so
  # a test can state the latency it wants directly.
  defp settle!(backend_id, depth, ttft_ms, opts \\ []) do
    at = DateTime.utc_now()

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: at,
      upstream_started_at: at,
      first_byte_at: DateTime.add(at, ttft_ms, :millisecond),
      completed_at: DateTime.add(at, ttft_ms + 100, :millisecond),
      status: :ok,
      http_status: 200,
      stream: true,
      requested_model: "displacement-model",
      resolved_model: "displacement-model",
      backend_id: backend_id,
      inflight_at_dispatch: depth,
      session: %{
        id: Keyword.get(opts, :session, "disp-#{System.unique_integer([:positive])}"),
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      request_body: ~s({"model":"displacement-model","messages":[]}),
      egress_path: :passthrough
    })
  end

  defp report do
    Displacement.report(DateTime.add(DateTime.utc_now(), -3600, :second), DateTime.utc_now())
  end

  defp backend(report, id), do: Enum.find(report.backends, &(&1.backend_id == id))

  describe "measuring a real queue" do
    test "a serialized backend's added wait shows up as time, per contended request" do
      for _ <- 1..3, do: settle!("serial-gpu", 0, 1000)
      for _ <- 1..2, do: settle!("serial-gpu", 1, 3000)
      Observe.sync()

      backend = backend(report(), "serial-gpu")

      assert backend.baseline_ttft_p50_ms == 1000.0
      assert backend.uncontended_requests == 3
      assert backend.contended_requests == 2
      # Two requests each waited 2s longer than they would have alone.
      assert backend.added_ms_total == 4000.0
      assert backend.added_ms_per_contended == 2000.0
    end

    test "each queue depth is reported with the volume behind it" do
      for _ <- 1..4, do: settle!("depth-detail", 0, 500)
      settle!("depth-detail", 2, 1500)
      Observe.sync()

      backend = backend(report(), "depth-detail")
      level = Enum.find(backend.levels, &(&1.depth == 2))

      assert level.requests == 1
      assert level.added_ms == 1000.0
    end
  end

  describe "refusing to manufacture a finding" do
    test "an uncontended backend nets out at approximately nothing" do
      # Depth varies, latency does not — which is what a cloud backend looks
      # like. A per-level clamp at zero would turn this scatter into a
      # confident positive cost.
      for _ <- 1..4, do: settle!("no-contention", 0, 1000)
      settle!("no-contention", 1, 1100)
      settle!("no-contention", 2, 900)
      Observe.sync()

      backend = backend(report(), "no-contention")

      assert_in_delta backend.added_ms_total, 0.0, 1.0
    end

    test "a backend never seen with an empty queue reports no baseline, not a zero one" do
      settle!("always-busy", 3, 2000)
      Observe.sync()

      backend = backend(report(), "always-busy")

      assert backend.baseline_ttft_p50_ms == nil
      assert backend.added_ms_total == nil
      assert backend.uncontended_requests == 0
    end

    test "a window with nothing measurable says so" do
      assert report().measurable? == false
    end
  end

  describe "delay suffered, not caused" do
    test "is broken down by the class that waited" do
      for _ <- 1..2, do: settle!("class-split", 0, 1000)
      settle!("class-split", 2, 4000)
      Observe.sync()

      [row] = report().suffered_by_class

      # One request faced a queue; whatever class it was, that is the class
      # this report can speak about. Who put the queue there is not recorded.
      assert row.requests == 1
      assert row.ttft_p50_ms == 4000.0
    end
  end
end
