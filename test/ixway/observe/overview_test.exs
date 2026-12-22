defmodule Ixway.Observe.OverviewTest do
  @moduledoc """
  The dashboard aggregator: one fold per node, coalesced, reconciled.

  Three properties, in descending order of how expensive they are to get
  wrong:

  1. **Folding never queries Postgres.** The whole point of consuming the
     ingest tail is to avoid an aggregate per settled request.
  2. **Broadcasts are coalesced.** Render rate must not track request rate, or
     a busy gateway re-renders every open dashboard thousands of times a
     second to show numbers nobody can read that fast.
  3. **The fold agrees with the ledger.** A fold that counts a row differently
     from `Ledger.summary/1` is a silent wrong-number bug, and the reconcile
     is what makes it loud.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe
  alias Ixway.Observe.{Ledger, Overview, Rollups}

  setup do
    on_exit(&Observe.sync/0)

    # Zeroes the server against this test's (empty) database, so folded state
    # cannot leak between tests through the shared named process.
    :ok = Overview.reconcile()
    :ok
  end

  defp broadcast(overrides \\ %{}) do
    row =
      Map.merge(
        %{
          id: Ecto.UUID.generate(),
          requested_at: DateTime.utc_now(),
          requested_model: "live-model",
          resolved_model: "live-model",
          backend_id: "live-backend",
          status: "ok",
          http_status: 200,
          stream: false,
          ttft_ms: 10,
          duration_ms: 20,
          input_tokens: 100,
          output_tokens: 10,
          cache_read_tokens: 40,
          cost_usd: "0.5",
          unpriced: false,
          saving_usd: "0.25",
          baseline_unpriced: false,
          interrupted: false,
          session_id: "live-session"
        },
        overrides
      )

    Phoenix.PubSub.broadcast(Ixway.PubSub, Observe.tail_topic(), {:gateway_request, row})
  end

  defp count_queries(fun) do
    parent = self()
    handler = {__MODULE__, System.unique_integer([:positive])}

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _e, _m, meta, _c -> send(parent, {:query, meta[:query]}) end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end

    drain([])
  end

  defp drain(acc) do
    receive do
      {:query, q} -> drain([q | acc])
    after
      50 -> acc
    end
  end

  defp bucket(hourly, at) do
    case Enum.find(hourly, &(DateTime.compare(&1.at, at) == :eq)) do
      nil -> 0
      slot -> slot.count
    end
  end

  defp beginning_of_hour(%DateTime{} = at),
    do: %{DateTime.truncate(at, :second) | minute: 0, second: 0, microsecond: {0, 0}}

  describe "folding the tiles" do
    test "a settled request moves every figure" do
      broadcast()
      snapshot = Overview.snapshot(:day)

      assert snapshot.summary.requests == 1
      assert Decimal.equal?(snapshot.summary.cost_usd, Decimal.new("0.5"))
      assert Decimal.equal?(snapshot.summary.saving_usd, Decimal.new("0.25"))
      assert snapshot.summary.input_tokens == 100
      assert snapshot.summary.output_tokens == 10
      assert snapshot.summary.cache_read_tokens == 40
      assert snapshot.live_rows == 1
    end

    test "folding never queries Postgres" do
      # The property the whole design exists for.
      queries =
        count_queries(fn ->
          for _n <- 1..20, do: broadcast()
          Overview.snapshot(:day)
        end)

      assert queries == [],
             "folding issued #{length(queries)} query/queries:\n" <>
               Enum.map_join(queries, "\n", &("  " <> &1))

      assert Overview.snapshot(:day).summary.requests == 20
    end

    test "an unpriced row counts but contributes no spend" do
      # The unpriced-is-not-zero rule through the fold: absent cost is unknown,
      # never a confident $0.
      broadcast(%{unpriced: true, cost_usd: nil, saving_usd: nil, baseline_unpriced: true})
      snapshot = Overview.snapshot(:day)

      assert snapshot.summary.requests == 1
      assert snapshot.summary.unpriced == 1
      assert snapshot.summary.baseline_unpriced == 1
      assert snapshot.summary.cost_usd == nil
    end

    test "an errored and an interrupted row land in their own counters" do
      broadcast(%{status: "upstream_error", http_status: 502})
      broadcast(%{interrupted: true})

      snapshot = Overview.snapshot(:day)
      assert snapshot.summary.errors == 1
      assert snapshot.summary.interrupted == 1
    end

    test "a policy refusal is not ok, and counted apart from failures" do
      broadcast(%{
        status: "gateway_error",
        http_status: 429,
        error: %{"type" => "rate_limit_error", "dimension" => "rpm"}
      })

      # A gateway fault shares the refusal's status; only the dimension differs.
      broadcast(%{status: "gateway_error", http_status: 529, error: %{"message" => "cooling"}})
      broadcast(%{status: "upstream_error", http_status: 502})
      broadcast()

      summary = Overview.snapshot(:day).summary
      assert summary.errors == 3
      assert summary.refused == 1
    end

    test "each window keeps its own figures" do
      # Two viewers can be looking at different windows; a server tracking only
      # "the current window" would be per-viewer state wearing a different hat.
      broadcast(%{requested_at: DateTime.add(DateTime.utc_now(), -3 * 3600, :second)})

      assert Overview.snapshot(:hour).summary.requests == 0
      assert Overview.snapshot(:day).summary.requests == 1
      assert Overview.snapshot(:week).summary.requests == 1
    end

    test "a row older than every window is ignored" do
      broadcast(%{requested_at: DateTime.add(DateTime.utc_now(), -30 * 24 * 3600, :second)})

      for window <- Overview.windows() do
        assert Overview.snapshot(window).summary.requests == 0
      end
    end
  end

  describe "folding the chart and the table" do
    test "a request lands in the bucket for its hour" do
      current = beginning_of_hour(DateTime.utc_now())
      before = bucket(Overview.snapshot(:day).hourly, current)

      broadcast()

      assert bucket(Overview.snapshot(:day).hourly, current) == before + 1
    end

    test "crossing an hour boundary creates the bucket rather than mis-filing the row" do
      next_hour = DateTime.add(beginning_of_hour(DateTime.utc_now()), 3600, :second)

      refute Enum.any?(
               Overview.snapshot(:day).hourly,
               &(DateTime.compare(&1.at, next_hour) == :eq)
             )

      broadcast(%{requested_at: DateTime.add(next_hour, 60, :second)})

      assert bucket(Overview.snapshot(:day).hourly, next_hour) == 1
    end

    test "repeats of one model and backend accumulate into a single row" do
      for _n <- 1..3, do: broadcast(%{resolved_model: "repeat-model", backend_id: "b1"})

      rows = Enum.filter(Overview.snapshot(:day).models, &(&1.model == "repeat-model"))
      assert [row] = rows
      assert row.requests == 3
    end

    test "the same model on two backends stays two rows" do
      # The unit is the deployment, not the model name. Collapsing these
      # would hide that one backend is doing all the spending.
      broadcast(%{resolved_model: "shared-model", backend_id: "alpha"})
      broadcast(%{resolved_model: "shared-model", backend_id: "beta"})

      rows = Enum.filter(Overview.snapshot(:day).models, &(&1.model == "shared-model"))
      assert length(rows) == 2
      assert rows |> Enum.map(& &1.backend_id) |> Enum.sort() == ~w(alpha beta)
    end

    test "rows stay ordered by spend, as the reconcile would order them" do
      broadcast(%{resolved_model: "cheap-model", backend_id: "b1", cost_usd: "0.01"})
      broadcast(%{resolved_model: "dear-model", backend_id: "b1", cost_usd: "9.00"})

      models = Overview.snapshot(:day).models
      costs = Enum.map(models, &Decimal.to_float(&1.cost_usd || Decimal.new(0)))

      assert costs == Enum.sort(costs, :desc)
      assert [%{model: "dear-model"} | _rest] = models
    end

    test "the hourly axis stays linear across a quiet gap" do
      # The fold keeps buckets in a map; the published list is materialized at
      # publish time. This pins what materialization must preserve: ascending,
      # contiguous, zero-filled — a chart that omits idle hours compresses the
      # time axis.
      now = DateTime.utc_now()
      broadcast()
      broadcast(%{requested_at: DateTime.add(now, 3 * 3600, :second)})

      hourly = Overview.snapshot(:day).hourly

      steps =
        hourly
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.map(fn [a, b] -> DateTime.diff(b.at, a.at, :second) end)

      assert Enum.uniq(steps) == [3600]
      assert bucket(hourly, beginning_of_hour(DateTime.add(now, 3 * 3600, :second))) == 1
    end
  end

  describe "coalesced broadcasts" do
    test "a burst of rows produces far fewer renders than rows" do
      # The property per-viewer folding could not provide at all: nobody can
      # read a thousand updates a second, and rendering them is pure cost.
      Phoenix.PubSub.subscribe(Ixway.PubSub, Overview.topic(:day))

      for _n <- 1..50, do: broadcast()

      # One flush interval is enough for the coalesced publish to land.
      assert_receive {:overview, :day, snapshot}, 2_000
      assert snapshot.summary.requests == 50

      # And the burst did not produce a message per row.
      assert drain_overview(1) < 50
    end

    test "a window nobody wrote to is not re-broadcast" do
      # Asserted on what `flush/0` published rather than on a message failing
      # to arrive inside 600ms. The old shape raced the periodic reconcile,
      # which republishes *every* window on a 15s cadence: roughly one full
      # suite run in four, the tick landed inside the window and the test
      # failed on the clock rather than on the behaviour. The reconcile timer
      # is off in test now, and this assertion no longer depends on either.
      broadcast(%{requested_at: DateTime.add(DateTime.utc_now(), -2 * 3600, :second)})

      published = Overview.flush()

      refute :hour in published,
             "the hour window was published for a row two hours older than it"

      # Not vacuous: the row did dirty the windows it belongs to.
      assert :day in published
    end
  end

  describe "reconcile" do
    test "agrees with the ledger when the fold is right" do
      # End to end through the real path: `Observe.emit/1` settles the row and
      # the writer broadcasts it, so the server folds exactly what production
      # emits.
      emit_real_request()
      Observe.sync()

      assert Overview.snapshot(:day).summary.requests == 1

      :ok = Overview.reconcile()

      snapshot = Overview.snapshot(:day)
      assert snapshot.drift == nil
      assert snapshot.summary.requests == 1
    end

    test "a refusal folded from the settlement broadcast agrees with the ledger" do
      # Through the writer, so the broadcast carries the recorded `error` the
      # fold decides by, and the reconcile reads the rollup's own count.
      emit_real_request(
        status: :gateway_error,
        http_status: 429,
        resolved_model: nil,
        backend_id: nil,
        error: %{"type" => "permission_error", "dimension" => "budget", "cause" => "reached"}
      )

      emit_real_request()
      Observe.sync()

      assert %{requests: 2, errors: 1, refused: 1} = Overview.snapshot(:day).summary

      :ok = Overview.reconcile()

      snapshot = Overview.snapshot(:day)
      assert snapshot.drift == nil
      assert %{requests: 2, errors: 1, refused: 1} = snapshot.summary
    end

    test "an over-count is reported rather than silently corrected" do
      # Nothing wrote this row to Postgres, so the reconcile finds one fewer
      # request than the fold built — the shape of a fold bug, surfaced.
      broadcast()
      assert Overview.snapshot(:day).summary.requests == 1

      :ok = Overview.reconcile()

      snapshot = Overview.snapshot(:day)
      assert snapshot.drift.requests == -1
      assert snapshot.summary.requests == 0
    end

    test "the by-model fold matches what the ledger would group" do
      # There is deliberately no runtime canary for this fold: making one
      # sound needs a consistent snapshot across statements, which
      # `Ledger.snapshot/1` cannot get, and a canary that cries wolf teaches
      # people to ignore the banner. This test is what replaces it, so it has
      # to compare the folded table against the query directly.
      emit_real_request()
      Observe.sync()

      folded = Overview.snapshot(:day).models

      :ok = Overview.reconcile()
      queried = Overview.snapshot(:day).models

      assert Enum.map(folded, &{&1.model, &1.backend_id, &1.requests}) ==
               Enum.map(queried, &{&1.model, &1.backend_id, &1.requests})
    end

    test "window expiry is not reported as drift" do
      # The false positive that fired constantly on a live deployment: a
      # rolling window sheds its tail between reconciles, and rows leaving is
      # the window working. Reported as drift it made the banner permanent,
      # which teaches people to ignore it.
      #
      # The hour window is the sharp case — anything older than an hour ages
      # out while the dashboard is open.
      emit_real_request()
      Observe.sync()
      :ok = Overview.reconcile()

      before = Overview.snapshot(:hour)
      assert before.summary.requests == 1

      # Aged to exactly the window start the last read used, so the next read's
      # start — a moment later — is past it. That is what the clock does to a
      # row on the boundary, and it puts the row in the band the expiry
      # accounting queries for.
      Repo.update_all(
        from(r in "gateway_requests", where: r.session_id == "reconcile-session"),
        set: [requested_at: before.from]
      )

      # Rewriting requested_at out-of-band is a test-only stand-in for the
      # clock; production expiry is time passing, which the hour buckets
      # handle natively. An out-of-band raw mutation must re-derive the
      # buckets, exactly as a real operator repair would.
      :ok = Rollups.rebuild()

      :ok = Overview.reconcile()

      snapshot = Overview.snapshot(:hour)
      assert snapshot.summary.requests == 0
      assert snapshot.drift == nil, "expiry was reported as drift: #{inspect(snapshot.drift)}"
    end

    test "a row already inside the last read is not folded on top of it" do
      # The other false positive, and the one that made the *figures* wrong
      # rather than just the banner: a row committed just before a reconcile is
      # already in those numbers while its broadcast is still travelling.
      emit_real_request()
      Observe.sync()
      :ok = Overview.reconcile()

      assert Overview.snapshot(:day).summary.requests == 1

      # Replay the row's own tail event, as an in-flight broadcast would.
      [row] = Ledger.recent(session_id: "reconcile-session", limit: 1)

      broadcast(%{
        id: row.id,
        requested_at: row.requested_at,
        inserted_at: row.inserted_at,
        resolved_model: row.resolved_model,
        backend_id: row.backend_id
      })

      assert Overview.snapshot(:day).summary.requests == 1,
             "a row inside the last read was counted twice"
    end

    test "resets live_rows so the marker counts since the last check" do
      broadcast()
      assert Overview.snapshot(:day).live_rows == 1

      :ok = Overview.reconcile()
      assert Overview.snapshot(:day).live_rows == 0
    end
  end

  describe "reconciling without blocking the fold" do
    # These drive the periodic path directly — `send(pid, :reconcile)` is the
    # exact message the production timer delivers — because `reconcile/0` is
    # the synchronous test/boot API and never has folds racing it.

    test "a row folded while a reconcile pass is in flight survives its completion" do
      Phoenix.PubSub.subscribe(Ixway.PubSub, Overview.topic(:day))

      emit_real_request()
      Observe.sync()

      # The pass's Postgres reads run off the GenServer, so this broadcast is
      # folded (and buffered) while they run. Mailbox order makes it
      # deterministic: the row is enqueued before the task can possibly reply.
      send(Process.whereis(Overview), :reconcile)
      broadcast()

      # The completion is the first publish carrying the read's watermark;
      # coalesced flushes of the live fold carry none (nothing has been read).
      snapshot = await_reconciled()

      assert snapshot.summary.requests == 2,
             "a row folded during the reconcile was lost at completion"

      assert snapshot.drift == nil
      assert snapshot.live_rows == 1
    end

    test "a row inside the in-flight read is not folded on top at completion" do
      emit_real_request()
      Observe.sync()
      :ok = Overview.reconcile()
      assert Overview.snapshot(:day).summary.requests == 1

      [row] = Ledger.recent(session_id: "reconcile-session", limit: 1)

      Phoenix.PubSub.subscribe(Ixway.PubSub, Overview.topic(:day))
      send(Process.whereis(Overview), :reconcile)

      # Replay the row's own tail event while the read runs, as an in-flight
      # broadcast would. It is inside the read (inserted_at at the watermark),
      # so the completion must not count it a second time.
      broadcast(%{
        id: row.id,
        requested_at: row.requested_at,
        inserted_at: row.inserted_at,
        resolved_model: row.resolved_model,
        backend_id: row.backend_id
      })

      snapshot = await_reconciled()

      assert snapshot.summary.requests == 1,
             "a row inside the in-flight read was folded on top of it"

      assert snapshot.drift == nil,
             "an absorbed row was mis-accounted as drift: #{inspect(snapshot.drift)}"
    end
  end

  defp await_reconciled do
    assert_receive {:overview, :day, snapshot}, 2_000
    if snapshot.watermark, do: snapshot, else: await_reconciled()
  end

  defp drain_overview(count) do
    receive do
      {:overview, :day, _snapshot} -> drain_overview(count + 1)
    after
      0 -> count
    end
  end

  defp emit_real_request(overrides \\ []) do
    %Observe.Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: "reconcile-session", agent_id: nil, parent: nil, source: "client_header"},
      request_body: ~s({"model":"reconcile-model","messages":[]}),
      response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}),
      requested_model: "reconcile-model",
      resolved_model: "reconcile-model",
      backend_id: "reconcile-backend",
      egress_path: :passthrough
    }
    |> struct!(overrides)
    |> Observe.emit()
  end
end
