defmodule Ixway.Routing.Intelligence.WorkerKindTest do
  @moduledoc """
  Task intent's deferred `kind` judgments (ADR-0287) through the System One
  worker: what schedules one, the stub judge call, the durable row and its
  ledger envelope, and the cache publication a later request reads as a
  judged or carried label. The judge is a local stub; nothing leaves the
  machine.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Intent, Key, Registry}
  alias Ixway.Gateway.Routing.{SystemOne, SystemOne.Cache, TaskIntent}
  alias Ixway.Observe.{RawCapture, RequestRecord}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Routing.Intelligence.{Config, Judgment, Questions, Worker}

  @claude %{backend: "fixture", model: "claude-std"}
  @gpt %{backend: "fixture", model: "gpt-big"}
  @pool [@claude, @gpt]

  @tasks [
    %{name: "architecture", definition: "Designing systems.", targets: [@gpt]},
    %{name: "ui", definition: "Front-end work.", targets: [@claude]}
  ]

  @name "ixway/tasks-worker"

  setup do
    old_config = Application.get_env(:ixway, Ixway.Gateway)
    snapshot = Registry.snapshot()
    old = :ets.lookup(SettingsCache.table(), Config.setting())
    Cache.reset()
    Cache.ready(Process.whereis(Cache))

    on_exit(fn ->
      Ixway.Observe.sync()
      Cache.reset()
      Application.put_env(:ixway, Ixway.Gateway, old_config)
      Registry.restore(snapshot)
      :ets.delete(SettingsCache.table(), Config.setting())
      Enum.each(old, &:ets.insert(SettingsCache.table(), &1))
    end)

    :ok
  end

  # A valid Choice answer: a distribution over every option, its top
  # option and that option's probability. The remainder goes to `unknown`.
  defp answers(label, p) do
    rest = Float.round(1.0 - p, 6)

    probabilities =
      %{"architecture" => 0.0, "ui" => 0.0, "unknown" => rest, "other" => 0.0}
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

  defp configure(opts \\ [], stub \\ []) do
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
      Config.profile(%{
        "provider" => "endpoint",
        "base_url" => "http://127.0.0.1:#{port}",
        "model" => "fixture-1",
        "credential" => nil,
        "residency" => "local",
        "rates" => %{"input" => "0.042", "output" => "0", "source" => "test declaration"}
      })

    {:ok, _} = Settings.put(Config.setting(), %{"judge" => profile})
    opts = Keyword.merge([tasks: @tasks, judge: "judge"], opts)

    intent = %Intent{
      name: @name,
      capability: :standard,
      mode: :shadow,
      pin: false,
      targets: @pool,
      strategy: {TaskIntent, opts}
    }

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
      intents: [Map.from_struct(intent)]
    )

    :ok = Registry.put_intent(intent)
    {intent, opts}
  end

  defp body(text \\ "Lay out the settings page."),
    do: %{"messages" => [%{"role" => "user", "content" => text}]}

  defp key!(attrs \\ %{}) do
    Repo.insert!(
      struct!(
        %Key{
          name: "kind-test-#{System.unique_integer([:positive])}",
          custody_kind: "system",
          project_id: Project.default_id(),
          key_hash: :crypto.strong_rand_bytes(32)
        },
        attrs
      )
    )
  end

  defp context(intent, key, session, body, signals) do
    %{
      intent: intent,
      key_role: nil,
      session_id: session,
      virtual_key_id: key.id,
      parsed_body: body,
      task_signals: signals
    }
  end

  # A settled request carrying exactly the replay the strategy recorded.
  defp request!(intent, opts, overrides \\ []) do
    key = Keyword.get_lazy(overrides, :key, fn -> key!() end)
    session = Keyword.get(overrides, :session, Ecto.UUID.generate())
    body = Keyword.get(overrides, :body, body())
    signals = Keyword.get(overrides, :signals, TaskIntent.signals(nil, nil, nil))

    {:ranked, _ranked, replay} =
      TaskIntent.rank(context(intent, key, session, body, signals), @pool, opts)

    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    request =
      Repo.insert!(%RequestRecord{
        id: id,
        virtual_key_id: key.id,
        project_id: key.project_id,
        session_id: session,
        session_source: Keyword.get(overrides, :session_source, "client_header"),
        request_class: Keyword.get(overrides, :request_class, "main"),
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
      request_body: Jason.encode!(body),
      response_body: "{}"
    })

    {request, key, session}
  end

  defp generation(request),
    do:
      get_in(request.routing_decision, [
        "strategy",
        "replay",
        "feature_values",
        "evidence_generation"
      ])

  defp evaluate(request, name \\ @name),
    do:
      Worker.evaluate(request.id, name,
        source: "live",
        strategy: "task_intent",
        generation: generation(request)
      )

  test "an unlabelled request schedules one kind judgment; the judgment then routes the session" do
    {intent, opts} = configure()
    {request, key, session} = request!(intent, opts)

    assert 1 == Worker.maybe_schedule(request)

    assert_enqueued(
      worker: Worker,
      args: %{
        request_id: request.id,
        intent: @name,
        generation: generation(request),
        strategy: "task_intent"
      }
    )

    assert {:ok, [row]} = evaluate(request)
    assert_receive {:system_one_call, "/v1/systemone", call}
    assert Map.keys(call["questions"]) == ["kind"]
    refute Jason.encode!(call["questions"]) =~ "subagent"
    assert row.purpose == "kind"
    assert row.verdict == "ready"
    assert row.reason == nil
    assert row.question_revision == Questions.revision("kind")
    assert row.generation == generation(request)

    # Claimed once per ask: a second job for the same ask makes no call.
    assert {:ok, []} = evaluate(request)
    refute_receive {:system_one_call, _, _}

    Ixway.Observe.sync()
    ledger = Repo.get!(RequestRecord, row.judge_request_id)
    assert ledger.request_class == "ixway_routing"
    assert ledger.virtual_key_id == key.id

    # The same ask is now judged; a new ask carries the session's label.
    same = context(intent, key, session, body(), TaskIntent.signals(nil, nil, nil))

    assert {:ranked, [@claude | _], %{feature_values: %{"source" => "judge"}}} =
             TaskIntent.rank(same, @pool, opts)

    next =
      context(intent, key, session, body("Now the footer."), TaskIntent.signals(nil, nil, nil))

    assert {:ranked, [@claude | _], replay} = TaskIntent.rank(next, @pool, opts)
    assert replay.feature_values["source"] == "carried"
    assert replay.feature_values["judgment_id"] == row.id
  end

  test "an uncertain judgment is recorded and does not route" do
    {intent, opts} = configure([], answers: answers("ui", 0.6))
    {request, key, session} = request!(intent, opts)
    assert {:ok, [row]} = evaluate(request)
    assert row.reason == "low_confidence"

    same = context(intent, key, session, body(), TaskIntent.signals(nil, nil, nil))
    assert {:ranked, @pool, %{fallback: "low_confidence"}} = TaskIntent.rank(same, @pool, opts)
  end

  test "an edited task list refuses the queued judgment as a changed policy" do
    {intent, opts} = configure()
    {request, _key, _session} = request!(intent, opts)

    [first | rest] = @tasks
    edited = Keyword.put(opts, :tasks, [Map.put(first, :definition, "Changed.") | rest])
    :ok = Registry.put_intent(%{intent | strategy: {TaskIntent, edited}})

    assert {:error, :inactive_or_changed_policy} = evaluate(request)
    refute_receive {:system_one_call, _, _}
  end

  test "requests a deterministic source decided, or that the judge may not see, schedule nothing" do
    {intent, opts} = configure()

    {header, _, _} = request!(intent, opts, signals: TaskIntent.signals("ui", nil, nil))
    assert 0 == Worker.maybe_schedule(header)

    {generated, _, _} = request!(intent, opts, session_source: "generated")
    assert 0 == Worker.maybe_schedule(generated)

    {internal, _, _} = request!(intent, opts, request_class: "ixway_routing")
    assert 0 == Worker.maybe_schedule(internal)

    private = key!(%{privacy_mode: true})
    signals = TaskIntent.signals(nil, nil, nil, key: private, request_id: Ecto.UUID.generate())
    {private_request, _, _} = request!(intent, opts, key: private, signals: signals)
    assert 0 == Worker.maybe_schedule(private_request)

    {off_intent, off_opts} = {intent, Keyword.put(opts, :discovery, "off")}
    :ok = Registry.put_intent(%{off_intent | strategy: {TaskIntent, off_opts}})
    {off, _, _} = request!(off_intent, off_opts)
    assert 0 == Worker.maybe_schedule(off)

    refute_enqueued(worker: Worker)
  end

  test "a key made private after its request settled is never judged" do
    {intent, opts} = configure()
    key = key!()
    {request, _key, _session} = request!(intent, opts, key: key)
    assert 1 == Worker.maybe_schedule(request)

    Repo.update!(Ecto.Changeset.change(key, privacy_mode: true))
    assert {:error, :inactive_or_changed_policy} = evaluate(request)
    refute_receive {:system_one_call, _, _}
    refute Repo.exists?(from j in Judgment, where: j.request_id == ^request.id)
  end

  test "a sub-agent's judgment is stored where only sub-agent requests read it" do
    {intent, opts} = configure()
    key = key!()
    session = Ecto.UUID.generate()
    sub = TaskIntent.signals(nil, "agent-7", nil, agent_header: :claude_code)
    {request, _key, _session} = request!(intent, opts, key: key, session: session, signals: sub)

    assert {:ok, [row]} = evaluate(request)

    assert row.generation ==
             TaskIntent.evidence_generation(TaskIntent.generation(intent, opts), :subagent)

    main = context(intent, key, session, body("Next."), TaskIntent.signals(nil, nil, nil))
    assert {:ranked, @pool, %{fallback: "no_label"}} = TaskIntent.rank(main, @pool, opts)

    sub_next = context(intent, key, session, body("Next."), sub)

    assert {:ranked, [@claude | _], %{feature_values: %{"source" => "carried"}}} =
             TaskIntent.rank(sub_next, @pool, opts)
  end

  test "a deployment with no Task intent profile schedules no kind judgment" do
    {:ok, profile} = Config.profile(%{"provider" => "typesafe"})
    {:ok, _} = Settings.put(Config.setting(), %{"judge" => profile})
    opts = [profile: "judge", purpose: "task", fallback: "declared"]

    intent = %Intent{
      name: "ixway/system-one-only",
      capability: :standard,
      mode: :enforce,
      pin: false,
      targets: @pool,
      strategy: {SystemOne, opts}
    }

    :ok = Registry.put_intent(intent)
    key = key!()
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    request = %{
      id: id,
      session_source: "client_header",
      virtual_key_id: key.id,
      request_class: "main",
      routing_decision: %{
        "intent" => intent.name,
        "strategy" => %{
          "replay" => %{"strategy" => "system_one", "feature_values" => %{"generation" => "g"}}
        }
      },
      requested_at: now
    }

    assert 1 == Worker.maybe_schedule(request)
    [job] = all_enqueued(worker: Worker)
    refute Map.has_key?(job.args, "strategy")
    assert Worker.kind_configuration(intent.name) == {:error, :intent_unavailable}
  end
end
