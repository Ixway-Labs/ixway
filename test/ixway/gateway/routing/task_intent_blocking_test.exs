defmodule Ixway.Gateway.Routing.TaskIntentBlockingTest do
  @moduledoc """
  Task intent's opt-in blocking first-request judge (ADR-0287): the consent
  it needs, the single call concurrent first requests share, its timeout
  and failure fallbacks, what it stores for the session, and that the
  request path it runs on reads no Postgres. The judge is a local stub.
  """

  use Ixway.DataCase, async: false

  import ExUnit.CaptureLog

  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Intent, Key, Registry, Router}
  alias Ixway.Gateway.Routing.{SystemOne.Cache, TaskIntent}
  alias Ixway.Gateway.Routing.TaskIntent.Judge
  alias Ixway.Observe.{RawCapture, RequestRecord}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Routing.Intelligence.{Client, Config, Judgment, Questions, Worker}

  @flights Ixway.Gateway.Routing.TaskIntent.Judge.TaskSupervisor

  @claude %{backend: "fixture", model: "claude-std"}
  @gpt %{backend: "fixture", model: "gpt-big"}
  @pool [@claude, @gpt]

  @tasks [
    %{name: "architecture", definition: "Designing systems.", targets: [@gpt]},
    %{name: "ui", definition: "Front-end work.", targets: [@claude]}
  ]

  @name "ixway/tasks-blocking"
  @settings [
    Config.setting(),
    "routing.task_intent.on_path",
    "routing.task_intent.timeout_blocking_ms"
  ]

  setup_all do
    # Initialize the evaluation client outside the blocking deadlines under test.
    profile = judge_profile([], %{"timeout_ms" => 10_000})
    {:ok, questions} = Questions.prepare("kind", @tasks, profile)
    assert {:ok, _} = Client.evaluate(profile, %{"opening" => "Choose a layout."}, questions)
    :ok
  end

  setup do
    snapshot = Registry.snapshot()
    old = Enum.flat_map(@settings, &:ets.lookup(SettingsCache.table(), &1))
    Cache.reset()
    Cache.ready(Process.whereis(Cache))
    Judge.reset()

    on_exit(fn ->
      Ixway.Observe.sync()
      Judge.reset()
      Cache.reset()
      Registry.restore(snapshot)
      Enum.each(@settings, &:ets.delete(SettingsCache.table(), &1))
      Enum.each(old, &:ets.insert(SettingsCache.table(), &1))
    end)

    :ok
  end

  defp answers(label, p) do
    probabilities =
      %{"architecture" => 0.0, "ui" => 0.0, "unknown" => Float.round(1.0 - p, 6), "other" => 0.0}
      |> Map.put(label, p)

    %{
      "kind" => %{
        "type" => "choice",
        "choice" => label,
        "confidence" => p,
        "probabilities" => probabilities
      }
    }
  end

  defp judge_profile(stub, overrides) do
    pid =
      start_supervised!(
        {Bandit,
         plug:
           {Ixway.SystemOneStub,
            Keyword.merge([owner: self(), answers: answers("ui", 0.96)], stub)},
         port: 0,
         ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    {:ok, profile} =
      Config.profile(
        Map.merge(
          %{
            "provider" => "endpoint",
            "base_url" => "http://127.0.0.1:#{port}",
            "model" => "fixture-1",
            "credential" => nil,
            "residency" => "local",
            "rates" => %{"input" => "0.042", "output" => "0", "source" => "test declaration"}
          },
          overrides
        )
      )

    profile
  end

  defp configure(options \\ []) do
    {stub, options} = Keyword.pop(options, :stub, [])
    {judge, options} = Keyword.pop(options, :judge, %{})
    profile = judge_profile(stub, judge)

    {:ok, _} = Settings.put(Config.setting(), %{"judge" => profile})

    if Keyword.has_key?(options, :consent),
      do: {:ok, _} = Settings.put(TaskIntent.on_path_setting(), options[:consent])

    {:ok, _} =
      Settings.put(
        "routing.task_intent.timeout_blocking_ms",
        Keyword.get(options, :timeout, 2_000)
      )

    opts = [tasks: @tasks, judge: "judge", discovery: "blocking"]

    intent = %Intent{
      name: @name,
      capability: :standard,
      mode: :enforce,
      pin: false,
      targets: @pool,
      strategy: {TaskIntent, opts}
    }

    :ok = Registry.put_intent(intent)
    {intent, opts}
  end

  defp key! do
    Repo.insert!(%Key{
      name: "blocking-test-#{System.unique_integer([:positive])}",
      custody_kind: "system",
      project_id: Project.default_id(),
      key_hash: :crypto.strong_rand_bytes(32)
    })
  end

  defp body(text \\ "Lay out the settings page."),
    do: %{"messages" => [%{"role" => "user", "content" => text}]}

  defp context(intent, key, overrides \\ %{}) do
    request_id = Map.get(overrides, :request_id, Ecto.UUID.generate())
    {signals, overrides} = Map.pop(overrides, :signals)

    Map.merge(
      %{
        intent: intent,
        key_role: nil,
        session_id: "session",
        virtual_key_id: key.id,
        project_id: key.project_id,
        parsed_body: body(),
        task_signals:
          signals || TaskIntent.signals(nil, nil, nil, key: key, request_id: request_id)
      },
      Map.delete(overrides, :request_id)
    )
  end

  # The blocking call's flight writes its row after answering the request;
  # wait for it before the test's sandbox goes away.
  defp drain_records do
    for pid <- Task.Supervisor.children(@flights) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    end

    :ok
  end

  defp ledger_rows do
    Ixway.Observe.sync()
    Repo.all(from r in RequestRecord, where: r.backend_id == "system_one:judge")
  end

  defp kind_rows, do: Repo.all(from j in Judgment, where: j.purpose == "kind")

  test "without the install-wide consent nothing is called" do
    {intent, opts} = configure(consent: false)
    key = key!()

    assert {:ranked, @pool, replay} = TaskIntent.rank(context(intent, key), @pool, opts)
    assert replay.fallback == "no_label"
    assert replay.feature_values["blocking"] == "consent_off"
    assert replay.feature_values["judge_wanted"] == true
    refute_receive {:system_one_call, _, _}, 200
  end

  test "with consent, one call decides the request and is carried for the session" do
    {intent, opts} = configure()
    key = key!()
    request_id = Ecto.UUID.generate()
    # When the request arrived: the claim is keyed on it, as the deferred
    # worker keys the same ask on the stored request's arrival.
    arrived = DateTime.add(DateTime.utc_now(), -2, :second)

    signals =
      TaskIntent.signals(nil, nil, nil, key: key, request_id: request_id, requested_at: arrived)

    assert {:ranked, [@claude | _], replay} =
             TaskIntent.rank(context(intent, key, %{signals: signals}), @pool, opts)

    assert replay.fallback == nil
    assert replay.feature_values["source"] == "blocking"
    assert replay.feature_values["label"] == "ui"
    assert replay.feature_values["judge_wanted"] == false
    assert_receive {:system_one_call, "/v1/systemone", call}
    assert Map.keys(call["questions"]) == ["kind"]

    # The same ask reads the judgment back; a new ask carries it.
    assert {:ranked, [@claude | _], %{feature_values: %{"source" => "judge"}}} =
             TaskIntent.rank(context(intent, key), @pool, opts)

    assert {:ranked, [@claude | _], %{feature_values: %{"source" => "carried"}}} =
             TaskIntent.rank(context(intent, key, %{parsed_body: body("Footer?")}), @pool, opts)

    refute_receive {:system_one_call, _, _}, 200

    drain_records()
    row = Repo.get!(Judgment, replay.feature_values["judgment_id"])
    assert row.purpose == "kind"
    assert row.verdict == "ready"
    assert row.request_id == request_id
    assert row.project_id == key.project_id
    assert row.source_requested_at == arrived
    assert row.timings["path"] == "blocking"
    assert is_binary(row.judge_request_id)
    assert Decimal.compare(row.reserved_usd, 0) == :gt
    # Written once, settled: a blocking call never leaves a pending claim.
    assert %DateTime{} = row.attempted_at

    assert [ledger] = ledger_rows()
    assert ledger.id == row.judge_request_id
    assert ledger.request_class == "ixway_routing"
    assert ledger.virtual_key_id == key.id

    # The deferred worker finds the ask already claimed and does not call.
    settled = settled_request!(intent, opts, key, replay)

    assert {:ok, []} =
             Worker.evaluate(settled.id, @name,
               source: "live",
               strategy: "task_intent",
               generation: replay.feature_values["evidence_generation"]
             )

    refute_receive {:system_one_call, _, _}, 200
  end

  test "concurrent first requests in one session share one call" do
    {intent, opts} = configure(stub: [pause: 800])
    key = key!()
    test_pid = self()

    # The first request leads; the others arrive while its call is running.
    leader =
      Task.async(fn ->
        TaskIntent.rank(
          context(intent, key, %{parsed_body: body("Style the footer.")}),
          @pool,
          opts
        )
      end)

    assert_receive {:system_one_call, "/v1/systemone", _call}, 2_000
    judged = "Style the footer."

    followers =
      1..4
      |> Enum.map(fn n ->
        text = if rem(n, 2) == 0, do: "Lay out the settings page.", else: "Style the footer."

        Task.async(fn ->
          result = TaskIntent.rank(context(intent, key, %{parsed_body: body(text)}), @pool, opts)
          send(test_pid, {:follower_mailbox, Process.info(self(), :messages)})
          {text, result}
        end)
      end)
      |> Task.await_many(5_000)

    assert {:ranked, [@claude | _], lead} = Task.await(leader, 5_000)
    assert lead.feature_values["source"] == "blocking"
    assert lead.feature_values["judge_wanted"] == false
    refute_receive {:system_one_call, _, _}, 300

    for {text, {:ranked, ranked, replay}} <- followers do
      assert hd(ranked) == @claude

      if text == judged do
        # The judged ask reads its own judgment and wants no other.
        assert replay.feature_values["source"] == "blocking"
        assert replay.feature_values["judge_wanted"] == false
      else
        # Another ask shares the call: it takes the carried label and is
        # still wanted for a deferred judgment of its own.
        assert replay.feature_values["source"] == "carried"
        assert replay.feature_values["blocking"] == "shared"
        assert replay.feature_values["judge_wanted"] == true
      end
    end

    # No result reaches a waiter's mailbox after it stopped waiting.
    for _ <- followers, do: assert_receive({:follower_mailbox, {:messages, []}})
    drain_records()
  end

  test "a waiter that times out is never sent the late result" do
    {intent, opts} = configure(stub: [pause: 400], timeout: 1_000)
    key = key!()

    leader =
      Task.async(fn -> TaskIntent.rank(context(intent, key), @pool, opts) end)

    assert_receive {:system_one_call, _, _}, 1_000
    # The follower's own deadline ends long before the leader's call does.
    {:ok, _} = Settings.put("routing.task_intent.timeout_blocking_ms", 50)
    other = context(intent, key, %{parsed_body: body("Another ask.")})
    assert {:ranked, @pool, replay} = TaskIntent.rank(other, @pool, opts)
    assert replay.feature_values["blocking"] == "judge_timeout"
    assert {:ranked, [@claude | _], _} = Task.await(leader, 5_000)
    refute_received {Judge, _, _}
    drain_records()
  end

  test "a judge that does not answer in time falls back once, and is not re-costed for that ask" do
    # Give the HTTP request time to reach the stub on a busy runner. The stub
    # sends its response after the deadline.
    {intent, opts} = configure(stub: [pause: 3_000])
    key = key!()

    assert {:ranked, @pool, replay} = TaskIntent.rank(context(intent, key), @pool, opts)
    assert replay.fallback == "judge_timeout"
    assert replay.feature_values["judge_wanted"] == true
    assert_receive {:system_one_call, _, _}, 1_000

    assert {:ranked, @pool, %{fallback: "judge_timeout"}} =
             TaskIntent.rank(context(intent, key), @pool, opts)

    refute_receive {:system_one_call, _, _}, 700
    drain_records()
    assert [row] = kind_rows()
    assert row.verdict == "error"
    assert row.reason == "judge_timeout"

    # The call's usage was never reported: its ledger entry is unpriced,
    # never a zero cost.
    assert [ledger] = ledger_rows()
    assert ledger.id == row.judge_request_id
    assert ledger.unpriced == true
    assert is_nil(ledger.cost_usd)
  end

  test "after a failed blocking call the deferred judge still has its one attempt" do
    {intent, opts} = configure(stub: [pause: 3_000])
    key = key!()

    assert {:ranked, @pool, replay} = TaskIntent.rank(context(intent, key), @pool, opts)
    assert replay.fallback == "judge_timeout"
    assert replay.feature_values["judge_wanted"] == true
    assert_receive {:system_one_call, _, _}, 1_000
    drain_records()

    # The deferred worker re-reads the profile from the configured topology.
    snapshot = Application.get_env(:ixway, Ixway.Gateway)
    on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway, snapshot) end)

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(snapshot || [], :intents, [Map.from_struct(intent)])
    )

    settled = settled_request!(intent, opts, key, replay)

    assert {:ok, [deferred]} =
             Worker.evaluate(settled.id, @name,
               source: "live",
               strategy: "task_intent",
               generation: replay.feature_values["evidence_generation"]
             )

    assert_receive {:system_one_call, "/v1/systemone", _call}, 2_000
    assert deferred.verdict == "ready"
    assert deferred.ask_hash == replay.feature_values["ask_hash"]
    assert [_blocking, _deferred] = kind_rows()
  end

  test "a failing judge is judge_unavailable" do
    {intent, opts} = configure(stub: [status: 500])
    key = key!()

    assert {:ranked, @pool, %{fallback: "judge_unavailable"}} =
             TaskIntent.rank(context(intent, key), @pool, opts)

    drain_records()
  end

  test "local admission refuses past the judge's calls per minute" do
    {intent, opts} = configure(judge: %{"calls_per_minute" => 1})
    key = key!()

    assert {:ranked, [@claude | _], _replay} =
             TaskIntent.rank(context(intent, key), @pool, opts)

    assert {:ranked, @pool, replay} =
             TaskIntent.rank(context(intent, key, %{session_id: "another"}), @pool, opts)

    assert replay.fallback == "judge_unavailable"
    assert replay.feature_values["blocking"] == "rate_limit"
    drain_records()
  end

  test "previews, private keys and ixway's own keys never block" do
    {intent, opts} = configure()
    key = key!()

    assert {:ranked, @pool, %{feature_values: %{"blocking" => "preview"}}} =
             TaskIntent.rank(context(intent, key, %{preview: true}), @pool, opts)

    private = %{key | privacy_mode: true}
    signals = TaskIntent.signals(nil, nil, nil, key: private, request_id: Ecto.UUID.generate())

    assert {:ranked, @pool, %{fallback: "private"}} =
             TaskIntent.rank(context(intent, key, %{signals: signals}), @pool, opts)

    # Every call ixway makes through its own front door carries a role key;
    # such a request is never ranked, so a judge can never judge itself.
    assert {:ranked, @pool, %{fallback: "internal_request"}} =
             TaskIntent.rank(context(intent, key, %{key_role: "routing"}), @pool, opts)

    refute_receive {:system_one_call, _, _}, 200
  end

  test "shadow mode, and so an observe-only key, records and never blocks" do
    {intent, opts} = configure()
    key = key!()
    shadow = %{intent | mode: :shadow}

    assert {:ranked, @pool, replay} = TaskIntent.rank(context(shadow, key), @pool, opts)
    assert replay.fallback == "no_label"
    assert replay.feature_values["blocking"] == "shadow"
    assert replay.feature_values["judge_wanted"] == true
    refute_receive {:system_one_call, _, _}, 200
  end

  test "a router preview resolves without calling the judge" do
    {intent, opts} = configure()
    key = key!()
    snapshot = Application.get_env(:ixway, Ixway.Gateway)
    on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway, snapshot) end)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "fixture",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "http://127.0.0.1:1",
          auth: :none,
          models: ["claude-std", "gpt-big"]
        }
      ],
      declared_capabilities:
        for(
          model <- ["claude-std", "gpt-big"],
          do: %{backend: "fixture", model: model, class: :standard, capabilities: [:completion]}
        ),
      intents: [Map.from_struct(%{intent | strategy: {TaskIntent, opts}})]
    )

    :ok = Registry.reload()

    assert {:ok, decision} =
             Router.preview(@name,
               session_id: "session",
               virtual_key_id: key.id,
               parsed_body: body(),
               task_signals:
                 TaskIntent.signals(nil, nil, nil, key: key, request_id: Ecto.UUID.generate())
             )

    assert decision.strategy.replay.feature_values["blocking"] == "preview"
    refute_receive {:system_one_call, _, _}, 200
  end

  test "the blocking call reads no Postgres on the request path" do
    {intent, opts} = configure()
    key = key!()
    test_pid = self()
    handler = {__MODULE__, System.unique_integer([:positive])}

    # The request process reads and writes nothing; the flight writes the
    # row only after it has answered (`Judge.flight/1`).
    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == test_pid, do: send(test_pid, {:repo_query, metadata[:query]})
      end,
      nil
    )

    try do
      assert {:ranked, [@claude | _], %{feature_values: %{"source" => "blocking"}}} =
               TaskIntent.rank(context(intent, key), @pool, opts)
    after
      :telemetry.detach(handler)
    end

    refute_received {:repo_query, _}
    drain_records()
  end

  test "a call is ledgered exactly once even when its request is killed mid-call" do
    {intent, opts} = configure(stub: [pause: 300])
    key = key!()

    request = spawn(fn -> TaskIntent.rank(context(intent, key), @pool, opts) end)
    assert_receive {:system_one_call, _, _}, 1_000
    Process.exit(request, :kill)

    drain_records()
    assert [row] = kind_rows()
    assert row.verdict == "ready"
    assert [ledger] = ledger_rows()
    assert ledger.id == row.judge_request_id
    assert ledger.unpriced == false
  end

  test "a row that cannot be written leaves the call ledgered and the request decided" do
    {intent, opts} = configure()
    key = key!()
    # A request id the judgment table cannot hold: the row write fails, as a
    # missing migration or an unavailable database would make it.
    signals = TaskIntent.signals(nil, nil, nil, key: key, request_id: "not-a-uuid")

    log =
      capture_log(fn ->
        assert {:ranked, [@claude | _], %{feature_values: %{"source" => "blocking"}}} =
                 TaskIntent.rank(context(intent, key, %{signals: signals}), @pool, opts)

        drain_records()
      end)

    assert log =~ "not-a-uuid"
    assert kind_rows() == []
    assert [_ledger] = ledger_rows()
  end

  test "with no process to make the call, nothing is called" do
    {intent, opts} = configure()
    key = key!()
    :ok = Supervisor.terminate_child(Judge.Supervisor, @flights)
    on_exit(fn -> Supervisor.restart_child(Judge.Supervisor, @flights) end)

    assert {:ranked, @pool, replay} = TaskIntent.rank(context(intent, key), @pool, opts)
    assert replay.fallback == "judge_unavailable"
    assert replay.feature_values["blocking"] == "judge_unavailable"
    refute_receive {:system_one_call, _, _}, 200
    assert Judge.inflight("judge") == 0

    # A failure to start is not the judge's failure: nothing is remembered.
    {:ok, _pid} = Supervisor.restart_child(Judge.Supervisor, @flights)

    assert {:ranked, [@claude | _], _} = TaskIntent.rank(context(intent, key), @pool, opts)
    drain_records()
  end

  test "a concurrency slot whose call was killed frees itself at its deadline" do
    {intent, opts} =
      configure(stub: [pause: 3_000], timeout: 1_500, judge: %{"max_concurrent" => 1})

    key = key!()
    started = System.monotonic_time(:millisecond)
    request = Task.async(fn -> TaskIntent.rank(context(intent, key), @pool, opts) end)
    assert_receive {:system_one_call, _, _}, 1_000
    assert Judge.inflight("judge") == 1

    # Kill the call's own process and its call: nothing releases the slot.
    for pid <- Task.Supervisor.children(@flights), do: Process.exit(pid, :kill)
    assert {:ranked, @pool, %{fallback: "judge_unavailable"}} = Task.await(request, 2_000)

    other = context(intent, key, %{session_id: "another"})

    assert {:ranked, @pool, %{feature_values: %{"blocking" => "concurrency_limit"}}} =
             TaskIntent.rank(other, @pool, opts)

    # At the call's deadline the slot stops counting.
    Process.sleep(max(started + 1_600 - System.monotonic_time(:millisecond), 0))
    assert Judge.inflight("judge") == 0
  end

  test "a refusal is re-checked on the next request, not remembered for the ask" do
    {intent, opts} = configure(stub: [pause: 800], judge: %{"max_concurrent" => 1})
    key = key!()

    first = Task.async(fn -> TaskIntent.rank(context(intent, key), @pool, opts) end)
    assert_receive {:system_one_call, _, _}, 1_000

    other = context(intent, key, %{session_id: "another"})

    assert {:ranked, @pool, %{feature_values: %{"blocking" => "concurrency_limit"}}} =
             TaskIntent.rank(other, @pool, opts)

    assert {:ranked, [@claude | _], _} = Task.await(first, 2_000)

    assert {:ranked, [@claude | _], %{feature_values: %{"source" => "blocking"}}} =
             TaskIntent.rank(other, @pool, opts)

    assert_receive {:system_one_call, _, _}, 1_000
    drain_records()
  end

  test "one deadline bounds the whole blocking step" do
    {intent, opts} = configure(stub: [pause: 3_000], timeout: 500)
    key = key!()

    {elapsed, result} =
      :timer.tc(fn -> TaskIntent.rank(context(intent, key), @pool, opts) end, :millisecond)

    assert {:ranked, @pool, %{fallback: "judge_timeout"}} = result
    # Nowhere near the call's own three seconds.
    assert elapsed < 1_000
    drain_records()
  end

  test "the blocking timeout is bounded to a few seconds" do
    setting = "routing.task_intent.timeout_blocking_ms"
    assert {:error, _} = Settings.put(setting, 10_000)
    assert {:error, _} = Settings.put(setting, 0)
    assert {:ok, _} = Settings.put(setting, 5_000)
  end

  test "the router shadows an observe-only key before the strategy, so it never blocks" do
    {intent, opts} = configure()
    key = key!()
    snapshot = Application.get_env(:ixway, Ixway.Gateway)
    on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway, snapshot) end)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "fixture",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "http://127.0.0.1:1",
          auth: :none,
          models: ["claude-std", "gpt-big"]
        }
      ],
      declared_capabilities:
        for(
          model <- ["claude-std", "gpt-big"],
          do: %{backend: "fixture", model: model, class: :standard, capabilities: [:completion]}
        ),
      intents: [Map.from_struct(%{intent | strategy: {TaskIntent, opts}})]
    )

    :ok = Registry.reload()

    route = fn observe_only ->
      Router.route(@name,
        session_id: "session-#{observe_only}",
        virtual_key_id: key.id,
        project_id: key.project_id,
        observe_only: observe_only,
        parsed_body: body(),
        task_signals:
          TaskIntent.signals(nil, nil, nil, key: key, request_id: Ecto.UUID.generate())
      )
    end

    assert {:ok, decision} = route.(true)
    assert decision.strategy.replay.feature_values["blocking"] == "shadow"
    refute_receive {:system_one_call, _, _}, 200

    # The same profile without the observe-only key does call.
    assert {:ok, decision} = route.(false)
    assert decision.strategy.replay.feature_values["source"] == "blocking"
    assert_receive {:system_one_call, _, _}, 1_000
    drain_records()
  end

  defp settled_request!(intent, _opts, key, replay) do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    request =
      Repo.insert!(%RequestRecord{
        id: id,
        virtual_key_id: key.id,
        project_id: key.project_id,
        session_id: "session",
        session_source: "client_header",
        request_class: "main",
        status: "ok",
        http_status: 200,
        ingress_dialect: "anthropic",
        stream: false,
        requested_at: DateTime.add(now, -1),
        completed_at: now,
        inserted_at: now,
        resolved_model: "claude-std",
        backend_id: "fixture",
        unpriced: true,
        idempotency_key: :crypto.hash(:sha256, id),
        chain_id: id,
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, id),
        routing_decision:
          %{"intent" => intent.name, "strategy" => %{"replay" => replay}}
          |> Jason.encode!()
          |> Jason.decode!()
      })

    Repo.insert!(%RawCapture{
      gateway_request_id: id,
      method: "POST",
      path: "/v1/messages",
      inserted_at: now,
      request_body: Jason.encode!(body()),
      response_body: "{}"
    })

    request
  end
end
