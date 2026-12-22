defmodule Ixway.Observe.Routing.Escalation.WorkerTest do
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Registry
  alias Ixway.Gateway.Routing.Escalation
  alias Ixway.Gateway.Routing.Escalation.Cache
  alias Ixway.Observe.{Derive, RawCapture}
  alias Ixway.Observe.Routing.Escalation.{Judgment, Report, State, Worker}

  setup do
    Cache.reset()
    Cache.ready()
    on_exit(fn -> Cache.reset() end)
    :ok
  end

  test "durable projection ignores offline escalations and is monotonic" do
    session = Ecto.UUID.generate()
    offline = row(session, "offline", "escalate")
    Repo.insert!(offline)
    State.refresh()
    assert :none = Cache.lookup(session, "ixway/escalate", "generation")
    live = Repo.insert!(row(session, "live", "escalate"))
    State.refresh()
    assert {:ok, %{judgment_id: id}} = Cache.lookup(session, "ixway/escalate", "generation")
    assert id == live.id
    Repo.insert!(row(session, "live", "adequate"))
    State.refresh()
    assert {:ok, %{judgment_id: ^id}} = Cache.lookup(session, "ixway/escalate", "generation")
  end

  test "duplicate claims cannot authorize duplicate spending" do
    attrs = Map.from_struct(row(Ecto.UUID.generate(), "offline", "pending"))
    assert {:ok, first} = Worker.claim(attrs)
    assert :already_claimed = Worker.claim(attrs)
    assert Repo.get!(Judgment, first.id).verdict == "pending"
  end

  test "publishing one committed latch performs no historical query" do
    live = Repo.insert!(row(Ecto.UUID.generate(), "live", "escalate"))
    parent = self()
    ref = make_ref()

    :telemetry.attach(
      ref,
      [:ixway, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == parent, do: send(parent, {:unexpected_query, metadata.query})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(ref) end)

    # Keep the detector live for publisher queries while unrelated observation
    # work can transact on this Repo at the same time.
    assert %{rows: [[1]]} = Repo.query!("SELECT 1")
    assert_receive {:unexpected_query, "SELECT 1"}
    assert %{rows: [[2]]} = Task.async(fn -> Repo.query!("SELECT 2") end) |> Task.await()

    assert :ok = State.publish(live)
    refute_receive {:unexpected_query, _query}

    assert {:ok, %{judgment_id: id}} =
             Cache.lookup(live.session_id, live.intent, live.generation)

    assert id == live.id
  end

  test "unconfigured and generated sessions enqueue nothing" do
    assert 0 == Worker.maybe_schedule(%{id: Ecto.UUID.generate(), session_source: "generated"})

    assert 0 ==
             Worker.maybe_schedule(%{
               id: Ecto.UUID.generate(),
               session_source: "client_header",
               routing_decision: %{}
             })
  end

  test "scheduled live answer judges once, persists cost identity and changes later ranking" do
    {intent, opts} = configured_intent()
    generation = Escalation.revision(intent, opts)
    request = recorded_answer(intent, generation)
    judge_id = Ecto.UUID.generate()
    start_judge(request_id: judge_id)

    assert 0 == Worker.maybe_schedule(%{request | request_class: "ixway_routing"})
    assert 1 == Worker.maybe_schedule(request)

    assert_enqueued(
      worker: Worker,
      args: %{request_id: request.id, intent: intent.name, generation: generation}
    )

    assert :ok =
             Worker.perform(%Oban.Job{
               args: %{
                 "request_id" => request.id,
                 "intent" => intent.name,
                 "generation" => generation
               }
             })

    assert_receive :judge_called

    assert :ok =
             Worker.perform(%Oban.Job{
               args: %{
                 "request_id" => request.id,
                 "intent" => intent.name,
                 "generation" => generation
               }
             })

    refute_received :judge_called
    judgment = Repo.one!(Judgment)
    assert judgment.judge_request_id == judge_id
    assert judgment.latency_ms >= 0
    assert {:ok, %{judgment_id: id}} = Cache.lookup(request.session_id, intent.name, generation)
    assert id == judgment.id

    report =
      Report.run(intent.name,
        source: "live",
        generation: generation,
        labels: %{request.id => "adequate"}
      )

    assert report.verdicts == %{"escalate" => 1}
    assert report.quality.disagreed == 1
    assert report.judge_cost.unpriced == 1
    assert report.judge_cost.usd == nil
    assert report.between_turns == %{no_next_request: 1}

    next = recorded_answer(intent, generation)

    next
    |> Ecto.Changeset.change(
      session_id: request.session_id,
      requested_at: DateTime.add(judgment.judged_at, 1, :second)
    )
    |> Repo.update!()

    assert Report.run(intent.name, source: "live").between_turns == %{ready_before_next: 1}

    next
    |> Ecto.Changeset.change(requested_at: DateTime.add(judgment.judged_at, -1, :millisecond))
    |> Repo.update!()

    assert Report.run(intent.name, source: "live").between_turns == %{next_arrived_first: 1}
  end

  test "failed judge keeps its billing identity through persistence and report" do
    {intent, opts} = configured_intent()
    generation = Escalation.revision(intent, opts)
    request = recorded_answer(intent, generation)

    judge =
      intent
      |> recorded_answer(generation)
      |> Ecto.Changeset.change(
        request_class: "ixway_routing",
        status: "upstream_error",
        http_status: 429,
        cost_usd: Decimal.new("0.03"),
        unpriced: false
      )
      |> Repo.update!()

    start_judge(status: 429, request_id: judge.id, notify: :failed_judge_called)

    assert :ok = perform_live(request, intent, generation)
    assert_receive :failed_judge_called
    assert :ok = perform_live(request, intent, generation)
    refute_received :failed_judge_called

    judgment = Repo.one!(Judgment)
    assert judgment.verdict == "error"
    assert judgment.reason == "status"
    assert judgment.judge_request_id == judge.id
    assert :none = Cache.lookup(request.session_id, intent.name, generation)

    report = Report.run(intent.name, source: "live", generation: generation)
    assert report.cost_details.judges.rows == 1
    assert report.cost_details.judges.verdicts == %{"error" => 1}
    assert Decimal.equal?(report.cost_details.judges.known_usd, "0.03")
    assert [%{request_id: id}] = report.cost_details.judges.requests
    assert id == judge.id
    # An observed partial amount is not a complete bill without usage evidence.
    assert report.cost_details.judges.usd == nil
  end

  test "changed queued policy spends nothing and offline judgments never latch" do
    {intent, opts} = configured_intent()
    generation = Escalation.revision(intent, opts)
    request = recorded_answer(intent, generation)

    assert {:error, :inactive_or_changed_policy} =
             Worker.evaluate(request.id, intent.name, source: "live", generation: "old")

    start_judge()

    assert {:ok, %{verdict: "escalate", source: "offline"}} =
             Worker.evaluate(request.id, intent.name)

    State.refresh()
    assert :none = Cache.lookup(request.session_id, intent.name, generation)
  end

  test "derivation records interrupted answers as exclusions without judging" do
    {intent, opts} = configured_intent()
    stub_judge_probe()
    generation = Escalation.revision(intent, opts)

    request =
      intent
      |> recorded_answer(generation)
      |> Ecto.Changeset.change(interrupted: true)
      |> Repo.update!()

    refute_receive :judge_called
    assert :ok = Derive.perform(%Oban.Job{args: %{"request_id" => request.id}})

    assert_enqueued(
      worker: Worker,
      args: %{request_id: request.id, intent: intent.name, generation: generation}
    )

    assert :ok = perform_live(request, intent, generation)
    refute_receive :judge_called
    assert %{verdict: "excluded", reason: "interrupted"} = Repo.one!(Judgment)
  end

  test "derivation records missing captures as exclusions without judging" do
    {intent, opts} = configured_intent()
    stub_judge_probe()
    generation = Escalation.revision(intent, opts)
    request = recorded_answer(intent, generation)
    Repo.delete_all(from c in RawCapture, where: c.gateway_request_id == ^request.id)

    refute_receive :judge_called
    assert :ok = Derive.perform(%Oban.Job{args: %{"request_id" => request.id}})

    assert_enqueued(
      worker: Worker,
      args: %{request_id: request.id, intent: intent.name, generation: generation}
    )

    assert :ok = perform_live(request, intent, generation)
    refute_receive :judge_called
    assert %{verdict: "excluded", reason: "capture_unavailable"} = Repo.one!(Judgment)
  end

  defp configured_intent do
    opts = [
      model: "claude-sonnet-4-20250514",
      prompt_file: "priv/routing/escalation/prompt.md",
      call: :deferred
    ]

    assert :ok = Escalation.validate_opts(opts)

    intent = %Ixway.Gateway.Intent{
      name: "ixway/escalation-test",
      capability: :chat,
      mode: :shadow,
      pin: false,
      targets: [%{backend: "test", model: "efficient"}],
      strategy: {Escalation, opts}
    }

    snapshot = Registry.snapshot()
    :ok = Registry.put_intent(intent)

    old = Application.get_env(:ixway, Ixway.Gateway.Routing.Classifier)

    Application.put_env(:ixway, Ixway.Gateway.Routing.Classifier,
      gateway_url: "http://127.0.0.1:4002"
    )

    on_exit(fn ->
      Registry.restore(snapshot)

      if old,
        do: Application.put_env(:ixway, Ixway.Gateway.Routing.Classifier, old),
        else: Application.delete_env(:ixway, Ixway.Gateway.Routing.Classifier)
    end)

    {intent, opts}
  end

  defp recorded_answer(intent, generation) do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    request =
      Repo.insert!(%Ixway.Observe.RequestRecord{
        id: id,
        session_id: Ecto.UUID.generate(),
        session_source: "client_header",
        status: "ok",
        http_status: 200,
        ingress_dialect: "anthropic",
        stream: false,
        requested_at: DateTime.add(now, -1),
        completed_at: now,
        inserted_at: now,
        resolved_model: "efficient",
        backend_id: "test",
        unpriced: true,
        idempotency_key: :crypto.hash(:sha256, id),
        chain_id: id,
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, id),
        routing_decision: %{
          "intent" => intent.name,
          "candidate_states" => [
            %{"backend" => "test", "model" => "efficient", "capability_class" => "standard"}
          ],
          "strategy" => %{"replay" => %{"feature_values" => %{"generation" => generation}}}
        }
      })

    Repo.insert!(%Ixway.Observe.RawCapture{
      gateway_request_id: id,
      method: "POST",
      path: "/v1/messages",
      inserted_at: now,
      request_body:
        Jason.encode!(%{
          "messages" => [%{"role" => "user", "content" => "What is two plus two?"}]
        }),
      response_body:
        Jason.encode!(%{
          "role" => "assistant",
          "stop_reason" => "end_turn",
          "content" => [%{"type" => "text", "text" => "Five."}]
        })
    })

    request
  end

  defp perform_live(request, intent, generation) do
    Worker.perform(%Oban.Job{
      args: %{
        "request_id" => request.id,
        "intent" => intent.name,
        "generation" => generation
      }
    })
  end

  defp stub_judge_probe, do: start_judge(reply: ~s({"verdict":"adequate"}))

  defp start_judge(opts \\ []) do
    opts =
      Keyword.merge(
        [owner: self(), notify: :judge_called, reply: ~s({"verdict":"escalate"})],
        opts
      )

    pid =
      start_supervised!({Bandit, plug: {Ixway.AgentHTTPStub, opts}, port: 0, ip: {127, 0, 0, 1}})

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    Application.put_env(:ixway, Ixway.Gateway.Routing.Classifier,
      gateway_url: "http://127.0.0.1:#{port}"
    )
  end

  defp row(session, source, verdict) do
    %Judgment{
      request_id: Ecto.UUID.generate(),
      session_id: session,
      intent: "ixway/escalate",
      generation: "generation",
      source: source,
      verdict: verdict,
      judged_at: DateTime.utc_now()
    }
  end
end
