defmodule IxwayWeb.Plugs.GatewayEscalationTest do
  @moduledoc "Actual HTTP gateway, settlement, queued derivation, loopback judge and later dispatch."
  use Ixway.DataCase, async: false
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Gateway.Routing.Escalation
  alias Ixway.Gateway.Routing.Escalation.Cache
  alias Ixway.Observe
  alias Ixway.Observe.{Derive, RawCapture, RequestRecord}
  alias Ixway.Observe.Routing.Escalation.{Judgment, Report, Worker}

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, parent) do
      {:ok, body, conn} = read_body(conn)
      body = Jason.decode!(body)
      model = body["model"]

      text =
        if model == "u4-judge" do
          send(parent, {:judge_waiting, self()})

          receive do
            {:release, verdict} -> Jason.encode!(%{verdict: verdict})
          after
            15_000 -> raise "test judge barrier was not released"
          end
        else
          send(parent, {:target_called, model})
          "Four."
        end

      if body["stream"],
        do: stream_response(conn, model, text),
        else: json_response(conn, model, text)
    end

    defp stream_response(conn, model, text) do
      events = [
        {"message_start",
         %{
           message: %{
             id: "msg_u4",
             type: "message",
             role: "assistant",
             model: model,
             content: [],
             usage: %{input_tokens: 10, output_tokens: 0}
           }
         }},
        {"content_block_start", %{index: 0, content_block: %{type: "text", text: ""}}},
        {"content_block_delta", %{index: 0, delta: %{type: "text_delta", text: text}}},
        {"content_block_stop", %{index: 0}},
        {"message_delta", %{delta: %{stop_reason: "end_turn"}, usage: %{output_tokens: 5}}},
        {"message_stop", %{}}
      ]

      body =
        Enum.map_join(events, "", fn {type, data} ->
          "event: #{type}\ndata: #{Jason.encode!(Map.put(data, :type, type))}\n\n"
        end)

      conn |> put_resp_content_type("text/event-stream") |> send_resp(200, body)
    end

    defp json_response(conn, model, text) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        200,
        Jason.encode!(%{
          id: "msg_u4",
          type: "message",
          role: "assistant",
          model: model,
          content: [%{type: "text", text: text}],
          stop_reason: "end_turn",
          stop_sequence: nil,
          usage: %{
            input_tokens: 10,
            output_tokens: 5,
            cache_read_input_tokens: 0,
            cache_creation_input_tokens: 0
          }
        })
      )
    end
  end

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    original_client = Application.get_env(:ixway, Ixway.Gateway.Routing.Classifier)
    upstream = listener({Upstream, self()})
    gateway = listener(IxwayWeb.Plugs.Gateway)
    Application.put_env(:ixway, Ixway.Gateway.Routing.Classifier, gateway_url: gateway)

    config = [
      backends: [
        %{
          id: "u4",
          dialect: :anthropic,
          engine: :cloud,
          base_url: upstream,
          auth: :none,
          models: ["u4-small", "u4-large", "u4-judge"],
          priority: 10
        }
      ],
      declared_capabilities: [
        %{backend: "u4", model: "u4-small", class: :standard, capabilities: [:completion]},
        %{backend: "u4", model: "u4-large", class: :frontier, capabilities: [:completion]},
        %{backend: "u4", model: "u4-judge", class: :standard, capabilities: [:completion]}
      ],
      intents: [intent()],
      baseline: nil,
      raw_capture: true
    ]

    Application.put_env(:ixway, Ixway.Gateway, config)
    Registry.reload()
    Cache.reset()
    Cache.ready()
    previous_role = Keys.key_for_role("routing")
    {:ok, role_key, _} = Keys.create_key(%{name: "u4-role", role: "routing"})
    {:ok, key, token} = Keys.create_key(%{name: "u4-user", default_intent: "ixway/u4"})

    on_exit(fn ->
      Observe.sync()
      Keys.revoke_key(key.name)
      Keys.revoke_key(role_key.name)
      if match?({:ok, _}, previous_role), do: Keys.cache_put(elem(previous_role, 1))
      Application.put_env(:ixway, Ixway.Gateway, original)

      if original_client,
        do: Application.put_env(:ixway, Ixway.Gateway.Routing.Classifier, original_client),
        else: Application.delete_env(:ixway, Ixway.Gateway.Routing.Classifier)

      Registry.reload()
      Cache.reset()
    end)

    %{
      gateway: gateway,
      token: token,
      key: key,
      role_key: role_key,
      config: config,
      session: Ecto.UUID.generate()
    }
  end

  test "a real queued judge cannot affect an overlapping request, then its exact evidence is consumed",
       ctx do
    first = request(ctx)
    assert first.resolved_model == "u4-small"
    assert Repo.get_by!(RawCapture, gateway_request_id: first.id).response_body =~ "Four."
    job = derive(first)
    task = Task.async(fn -> Worker.perform(job) end)
    assert_receive {:judge_waiting, handler}, 5_000
    overlapping = request(ctx)
    assert overlapping.resolved_model == "u4-small"
    assert Repo.one!(Judgment).verdict == "pending"
    send(handler, {:release, "escalate"})
    assert :ok = Task.await(task, 5_000)
    Observe.sync()
    judgment = Repo.one!(Judgment)
    judge = Repo.get!(RequestRecord, judgment.judge_request_id)
    assert judge.request_class == "ixway_routing"
    assert judge.virtual_key_id == ctx.role_key.id
    assert judge.resolved_model == "u4-judge"
    assert judge.usage != nil
    assert :ok = Derive.perform(derive_job(judge.id))
    refute_enqueued(worker: Worker, args: %{request_id: judge.id})
    assert :ok = Worker.perform(job)
    refute_received {:judge_waiting, _}
    later = request(ctx)
    assert later.resolved_model == "u4-large"
    evidence = get_in(later.routing_decision, ["strategy", "replay", "feature_values"])
    assert evidence["judgment_id"] == judgment.id
    assert evidence["answer_request_id"] == first.id
    assert evidence["generation"] == judgment.generation
    report = Report.run("ixway/u4", source: "live", generation: judgment.generation)

    assert [%{status: :consumed, first_consumed_request_id: consumed_id, overlapping_requests: 1}] =
             report.dispatch_consumption.judgments

    assert consumed_id == later.id

    limited =
      Report.run("ixway/u4", source: "live", generation: judgment.generation, decision_limit: 1)

    assert [%{status: :observation_limit, truncated: true}] =
             limited.dispatch_consumption.judgments

    budgeted =
      Report.run("ixway/u4",
        source: "live",
        generation: judgment.generation,
        observation_budget: 1
      )

    assert budgeted.dispatch_consumption.observed_decision_references == 1

    assert [%{status: :observation_limit, truncated: true}] =
             budgeted.dispatch_consumption.judgments

    bounded =
      Report.run("ixway/u4",
        source: "live",
        generation: judgment.generation,
        until: overlapping.requested_at
      )

    assert [%{status: :overlapping_only, first_consumed_request_id: nil}] =
             bounded.dispatch_consumption.judgments

    assert Enum.count(all_enqueued(worker: Worker), &(&1.args["request_id"] == first.id)) == 1
    assert_receive {:target_called, "u4-small"}
    assert_receive {:target_called, "u4-small"}
    assert_receive {:target_called, "u4-large"}
    refute_received {:target_called, _}
  end

  test "unknown judgment never latches and duplicate queued execution never spends twice", ctx do
    first = request(ctx)
    job = derive(first)
    task = Task.async(fn -> Worker.perform(job) end)
    assert_receive {:judge_waiting, handler}, 5_000
    send(handler, {:release, "unknown"})
    assert :ok = Task.await(task, 5_000)
    assert Repo.one!(Judgment).verdict == "unknown"
    assert request(ctx).resolved_model == "u4-small"
    assert :ok = Worker.perform(job)
    refute_received {:judge_waiting, _}
  end

  test "off pauses in-flight evidence, unchanged re-enable reuses it, epoch reset isolates it",
       ctx do
    first = request(ctx)
    job = derive(first)
    task = Task.async(fn -> Worker.perform(job) end)
    assert_receive {:judge_waiting, handler}, 5_000
    configure(ctx, call: :off)
    send(handler, {:release, "escalate"})
    assert :ok = Task.await(task, 5_000)
    off = request(ctx)
    assert off.resolved_model == "u4-large"
    assert off.routing_decision["reason"] != "strategy"
    configure(ctx, call: :deferred)
    assert request(ctx).resolved_model == "u4-large"
    configure(ctx, call: :deferred, epoch: "reset")
    reset = request(ctx)
    assert reset.resolved_model == "u4-small"
    refute get_in(reset.routing_decision, ["strategy", "replay", "feature_values", "judgment_id"])
  end

  test "a malformed judge keeps its ledger identity and cannot escalate", ctx do
    first = request(ctx)
    job = derive(first)
    task = Task.async(fn -> Worker.perform(job) end)
    assert_receive {:judge_waiting, handler}, 5_000
    send(handler, {:release, "not-a-verdict"})
    assert :ok = Task.await(task, 5_000)
    Observe.sync()
    judgment = Repo.one!(Judgment)
    assert judgment.verdict == "error"
    assert judgment.reason == "unparseable_verdict"
    assert Repo.get!(RequestRecord, judgment.judge_request_id).request_class == "ixway_routing"
    assert request(ctx).resolved_model == "u4-small"
  end

  test "a worker crash after its claim leaves pending evidence and retry makes no second call",
       ctx do
    first = request(ctx)
    job = derive(first)
    {pid, monitor} = spawn_monitor(fn -> Worker.perform(job) end)
    assert_receive {:judge_waiting, handler}, 5_000
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    assert Repo.one!(Judgment).verdict == "pending"
    assert :ok = Worker.perform(job)
    refute_received {:judge_waiting, _}
    send(handler, {:release, "escalate"})
    assert request(ctx).resolved_model == "u4-small"
  end

  test "an epoch changed during the judge call never consumes the old result", ctx do
    first = request(ctx)
    job = derive(first)
    task = Task.async(fn -> Worker.perform(job) end)
    assert_receive {:judge_waiting, handler}, 5_000
    configure(ctx, epoch: "new-before-completion")
    send(handler, {:release, "escalate"})
    assert :ok = Task.await(task, 5_000)
    judgment = Repo.one!(Judgment)
    later = request(ctx)
    assert later.resolved_model == "u4-small"

    assert get_in(later.routing_decision, ["strategy", "replay", "feature_values", "generation"]) !=
             judgment.generation
  end

  test "shadow to enforce changes generation even when the shadow judge finishes afterward",
       ctx do
    shadow = %{intent() | mode: :shadow, requested_tier: :floor}
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(ctx.config, :intents, [shadow]))
    Registry.reload()
    # A literal intent has no frontier-named requested-model floor; efficient
    # declared order makes this an eligible shadow answer, not a capable read.
    first = request(Map.put(ctx, :model, "ixway/u4"))
    assert first.resolved_model == "u4-small"
    job = derive(first)
    task = Task.async(fn -> Worker.perform(job) end)
    assert_receive {:judge_waiting, handler}, 5_000
    configure(ctx, [])
    send(handler, {:release, "escalate"})
    assert :ok = Task.await(task, 5_000)
    judgment = Repo.one!(Judgment)
    later = request(ctx)
    assert later.resolved_model == "u4-small"

    assert get_in(later.routing_decision, ["strategy", "replay", "feature_values", "generation"]) !=
             judgment.generation
  end

  defp configure(ctx, overrides) do
    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(ctx.config, :intents, [intent(overrides)])
    )

    Registry.reload()
  end

  defp intent(overrides \\ []) do
    %{
      name: "ixway/u4",
      capability: :standard,
      mode: :enforce,
      requested_tier: :hint,
      pin: false,
      targets: [%{backend: "u4", model: "u4-small"}, %{backend: "u4", model: "u4-large"}],
      strategy:
        {Escalation,
         Keyword.merge(
           [
             model: "u4-judge",
             prompt_file: "priv/routing/escalation/prompt.md",
             call: :deferred,
             timeout_ms: 10_000
           ],
           overrides
         )}
    }
  end

  defp request(ctx) do
    response =
      Req.post!(
        url: ctx.gateway <> "/v1/messages",
        retry: false,
        headers: [{"x-api-key", ctx.token}, {"x-ixway-session-id", ctx.session}],
        json: %{
          model: Map.get(ctx, :model, "u4-large"),
          max_tokens: 32,
          messages: [%{role: "user", content: "What is two plus two?"}]
        }
      )

    assert response.status == 200
    [id] = Req.Response.get_header(response, "x-ixway-request-id")
    Observe.sync()
    Repo.get!(RequestRecord, id)
  end

  defp derive(request) do
    assert :ok = Derive.perform(derive_job(request.id))
    [job] = all_enqueued(worker: Worker, args: %{request_id: request.id})
    job
  end

  defp derive_job(id) do
    [job] = all_enqueued(worker: Derive, args: %{request_id: id})
    job
  end

  defp listener(plug) do
    pid =
      start_supervised!({Bandit, plug: plug, scheme: :http, ip: :loopback, port: 0},
        id: make_ref()
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end
end
