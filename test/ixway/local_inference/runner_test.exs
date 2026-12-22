defmodule Ixway.LocalInference.RunnerTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.{Backend, Keys, Registry}
  alias Ixway.Gateway.Qualification.{Authority, Identity}

  alias Ixway.LocalInference.{
    Control,
    Deployment,
    DeploymentFacts,
    Evidence,
    Helper,
    Run,
    Runner,
    Runs,
    Step
  }

  alias Ixway.Observe
  alias Ixway.Operator.GatewayConfig
  alias Ixway.Repo
  alias IxwayWeb.Configure.{LocalQualificationChange, Review}
  alias IxwayWeb.Plugs.Gateway

  setup do
    Ixway.GlobalState.isolate()
    mode = start_supervised!({Agent, fn -> :known end})

    upstream = fn conn, _ ->
      {:ok, bytes, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(bytes)
      last = List.last(body["messages"])

      message =
        if last["role"] == "tool" do
          values =
            if String.starts_with?(last["content"], "{") do
              Jason.decode!(last["content"])
            else
              Map.new(String.split(last["content"], "\n", trim: true), fn line ->
                [key, value] = String.split(line, "=")
                {key, String.to_integer(value)}
              end)
            end

          report =
            Map.merge(values, %{
              "combined" => values["queue"] + values["retry"],
              "source" => "config/settings.txt"
            })

          %{role: "assistant", content: Jason.encode!(report)}
        else
          %{
            role: "assistant",
            content: nil,
            tool_calls: [
              %{
                id: "call-fixture",
                type: "function",
                function: %{
                  name: "read_file",
                  arguments: Jason.encode!(%{path: "config/settings.txt"})
                }
              }
            ]
          }
        end

      reason = if last["role"] == "tool", do: "stop", else: "tool_calls"

      response = %{
        id: "chat-fixture",
        object: "chat.completion",
        model: "tiny",
        choices: [%{index: 0, message: message, finish_reason: reason}],
        usage: %{prompt_tokens: 12, completion_tokens: 8, total_tokens: 20}
      }

      response =
        case Agent.get(mode, & &1) do
          {:hold, parent} ->
            send(parent, {:trial_dispatched, self()})

            receive do
              :continue_trial -> response
            after
              5000 -> flunk("trial was never released")
            end

          :unknown ->
            Map.delete(response, :usage)

          :overrun ->
            put_in(response, [:usage, :completion_tokens], 257)

          _ ->
            response
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(response))
    end

    engine =
      start_supervised!({Bandit, plug: upstream, port: 0, ip: {127, 0, 0, 1}},
        id: :fixture_engine
      )

    {:ok, {_, engine_port}} = ThousandIsland.listener_info(engine)

    server =
      start_supervised!({Bandit, plug: Gateway, port: 0, ip: {127, 0, 0, 1}},
        id: :fixture_gateway
      )

    {:ok, {_, gateway_port}} = ThousandIsland.listener_info(server)
    original = Application.get_env(:ixway, Ixway.Gateway)

    config = %{
      id: "trial-fixture",
      engine: :ollama,
      location: :local,
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:#{engine_port}",
      models: ["tiny"],
      auth: :none,
      priority: 1,
      resource_group: "trial-fixture-card-#{System.unique_integer([:positive])}",
      resource_authority: :qualified_v1
    }

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [config],
      aliases: [],
      intents: [
        %{
          name: "ixway/qualified-helper",
          capability: :light,
          residency: :local_only,
          pin: false,
          targets: [%{backend: config.id, model: "tiny"}]
        }
      ],
      baseline: nil,
      declared_capabilities: [
        %{backend: config.id, model: "tiny", class: :light, capabilities: [:completion, :tools]}
      ],
      raw_capture: true
    )

    Registry.reload()
    scope = Scope.for_user(user_fixture(%{role: "owner"}))
    {:ok, backend} = Registry.backend(config.id)

    assert {:ok, _} =
             Control.reserve_resource(scope, %{
               "resource_key" => Backend.capacity_key(backend),
               "direct_work" => "exclusive",
               "capacity" => 1,
               "gateway_fence_ref" => "fixture:only-test-gateway",
               "engine_fence_ref" => "fixture:owned-stub-terminal",
               "proof_ref" => "fixture:owned-stub",
               "cancellation" => "retain_uncertain",
               "max_request_bytes" => 4096,
               "max_output_tokens" => 256,
               "context_tokens" => 4096,
               "template_reserve_tokens" => 512,
               "dialects" => ["openai_chat"]
             })

    assert :ok = Authority.refresh_sync()

    deployment =
      Repo.insert!(%Deployment{
        backend: backend.id,
        model: "tiny",
        deployment_fingerprint: Identity.deployment(backend, "tiny"),
        treatment_fingerprint: Identity.treatment(:openai_chat, Gateway.revision()),
        source_revision: GatewayConfig.current_with_metadata().revision,
        facts: DeploymentFacts.unknown(),
        observed_at: DateTime.utc_now(),
        reviewed_at: DateTime.utc_now(),
        reviewed_by_id: scope.user.id
      })

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      Authority.refresh_sync()
    end)

    %{scope: scope, deployment: deployment, url: "http://127.0.0.1:#{gateway_port}", mode: mode}
  end

  test "a reviewed fixture trial uses the normal gateway ledger and independent repository checks",
       ctx do
    params = %{
      "split" => "development",
      "max_seconds" => 120,
      "retain_artifacts" => true,
      "assurance_basis" => "immutable_deployment",
      "assurance_ref" => "fixture:immutable-stub-only"
    }

    assert {:ok, run} =
             Runs.propose(ctx.scope, ctx.deployment.id, params, Gateway.revision())

    assert {:error, :trial_not_admitted} = Runner.run(run.id, ctx.url)

    assert {:ok, approved} =
             Runs.approve(ctx.scope, run.id, Runs.fingerprint(run), Gateway.revision())

    assert {:ok, running} = Runs.start(ctx.scope, approved.id)
    assert {:ok, completed} = Runner.run(running.id, ctx.url)
    on_exit(fn -> File.rm_rf!(Path.join(System.tmp_dir!(), "ixway-local-trial-" <> run.id)) end)
    assert completed.state == "completed"
    assert Repo.get!(Ixway.Gateway.Key, run.key_id).status == "revoked"
    assert Map.keys(completed.outcomes["cases"]) |> Enum.sort() == Helper.cases("development")

    assert Enum.all?(completed.outcomes["cases"], fn {_, result} ->
             result["state"] == "passed"
           end)

    steps = Repo.all(Step)
    assert length(steps) == 4
    assert Enum.all?(steps, &(&1.state == "recorded" and &1.gateway_request_id != nil))

    for step <- steps do
      assert step.facts["unpriced"] == false
      assert Decimal.equal?(step.facts["cost_usd"], Decimal.new(0))
    end

    assert {:error, _} = Runs.authorize_step(run.id, "dev-a", Helper.body("dev-a", "tiny"))
    assert {:error, _} = Authority.lookup(run.key_id)
  end

  test "a second runner cannot revoke a trial while its owner is executing", ctx do
    params = %{
      "split" => "development",
      "retain_artifacts" => true,
      "assurance_basis" => "immutable_deployment",
      "assurance_ref" => "fixture:overlapping-trial"
    }

    {:ok, run} = Runs.propose(ctx.scope, ctx.deployment.id, params, Gateway.revision())
    on_exit(fn -> File.rm_rf!(Path.join(System.tmp_dir!(), "ixway-local-trial-" <> run.id)) end)
    {:ok, _} = Runs.approve(ctx.scope, run.id, Runs.fingerprint(run), Gateway.revision())
    {:ok, _} = Runs.start(ctx.scope, run.id)
    parent = self()
    Agent.update(ctx.mode, fn _ -> {:hold, parent} end)
    task = Task.async(fn -> Runner.run(run.id, ctx.url) end)

    assert_receive {:trial_dispatched, handler}, 5000
    assert {:error, :trial_already_started} = Runner.run(run.id, ctx.url)
    assert Repo.get!(Run, run.id).state == "running"
    assert Repo.get!(Ixway.Gateway.Key, run.key_id).status == "qualified"
    Agent.update(ctx.mode, fn _ -> :known end)
    send(handler, :continue_trial)
    assert {:ok, %{state: "completed"}} = Task.await(task)
  end

  test "the reviewed trial reference starts the bounded runner only after checked approval",
       ctx do
    params = %{
      "split" => "development",
      "retain_artifacts" => true,
      "assurance_basis" => "immutable_deployment",
      "assurance_ref" => "fixture:reviewed-stub"
    }

    assert {:ok, run} =
             Runs.propose(ctx.scope, ctx.deployment.id, params, Gateway.revision())

    on_exit(fn -> File.rm_rf!(Path.join(System.tmp_dir!(), "ixway-local-trial-" <> run.id)) end)

    change =
      LocalQualificationChange.change(
        :trial,
        %{id: run.id, origin: ctx.url},
        Runs.fingerprint(run)
      )

    assert :erlang.external_size(change.payload) < 1024

    assert {:error, :stale_revision} =
             LocalQualificationChange.commit(ctx.scope, %{
               change
               | revision: "obsolete"
             })

    assert Repo.all(Step) == []

    assert {:ok, %{state: "running"}} =
             LocalQualificationChange.commit(ctx.scope, change)

    Ixway.TestSync.await(
      Authority,
      fn -> Repo.get!(Run, run.id).state == "completed" end,
      5_000
    )

    assert length(Repo.all(Step)) == 4
  end

  test "near misses and arbitrary filesystem tools cannot expand the frozen workflow" do
    body = Helper.body("dev-a", "tiny")
    assert Helper.allowed?("dev-a", body, "tiny")
    refute Helper.allowed?("dev-b", body, "tiny")
    refute Helper.allowed?("dev-a", Map.put(body, "n", 2), "tiny")

    assert {:error, :tool_not_granted} =
             Helper.tool_path(%{
               "type" => "function",
               "function" => %{"name" => "read_file", "arguments" => ~s({"path":"../../secrets"})}
             })

    refute Helper.contents("dev-a") == Helper.contents("confirm-a")
    assert {:ok, _} = Jason.decode(Helper.contents("confirm-a"))
  end

  test "Discard retires a proposed trial without blocking its replacement", ctx do
    params = %{
      "split" => "development",
      "retain_artifacts" => true,
      "assurance_basis" => "immutable_deployment",
      "assurance_ref" => "fixture:discard"
    }

    assert {:ok, run} =
             Runs.propose(ctx.scope, ctx.deployment.id, params, Gateway.revision())

    change =
      LocalQualificationChange.change(
        :trial,
        %{id: run.id, origin: ctx.url},
        Runs.fingerprint(run)
      )

    socket =
      Phoenix.Component.assign(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}},
        area: "providers",
        tab: nil,
        current_scope: ctx.scope
      )

    socket = socket |> Review.init() |> Review.stage_object(change)
    assert {:noreply, discarded} = Review.handle_event("discard_draft", %{}, socket)
    assert Review.draft(discarded.assigns) == %{}
    assert Repo.get!(Run, run.id).state == "cancelled"
    assert Repo.get!(Ixway.Gateway.Key, run.key_id).status == "revoked"
    assert Repo.all(Step) == []

    assert {:ok, _replacement} =
             Runs.propose(ctx.scope, ctx.deployment.id, params, Gateway.revision())
  end

  test "discarding an obsolete draft cannot cancel a started trial", ctx do
    params = %{
      "split" => "development",
      "retain_artifacts" => true,
      "assurance_basis" => "immutable_deployment",
      "assurance_ref" => "fixture:started"
    }

    assert {:ok, run} =
             Runs.propose(ctx.scope, ctx.deployment.id, params, Gateway.revision())

    change =
      LocalQualificationChange.change(
        :trial,
        %{id: run.id, origin: ctx.url},
        Runs.fingerprint(run)
      )

    assert {:ok, _} =
             Runs.approve(ctx.scope, run.id, Runs.fingerprint(run), Gateway.revision())

    assert {:ok, _} = Runs.start(ctx.scope, run.id)
    assert :ok = LocalQualificationChange.discard(ctx.scope, change)
    assert Repo.get!(Run, run.id).state == "running"
    assert Repo.get!(Ixway.Gateway.Key, run.key_id).status == "qualified"
  end

  test "unknown usage stops the run and keeps every offered task in the denominator", ctx do
    Agent.update(ctx.mode, fn _ -> :unknown end)

    params = %{
      "split" => "development",
      "retain_artifacts" => true,
      "assurance_basis" => "immutable_deployment",
      "assurance_ref" => "fixture:immutable-stub-only"
    }

    assert {:ok, run} =
             Runs.propose(ctx.scope, ctx.deployment.id, params, Gateway.revision())

    on_exit(fn -> File.rm_rf!(Path.join(System.tmp_dir!(), "ixway-local-trial-" <> run.id)) end)

    assert {:ok, _} =
             Runs.approve(ctx.scope, run.id, Runs.fingerprint(run), Gateway.revision())

    assert {:ok, _} = Runs.start(ctx.scope, run.id)
    assert {:ok, %{state: "incomplete"} = result} = Runner.run(run.id, ctx.url)
    assert map_size(result.outcomes["cases"]) == 2

    assert Enum.count(result.outcomes["cases"], fn {_, value} ->
             value["state"] == "not_started"
           end) == 1

    assert [%{gateway_request_id: id}] = Repo.all(Step)
    assert is_binary(id)
    assert {:error, _} = Authority.lookup(run.key_id)
  end

  test "an engine that exceeds the actual output budget cannot qualify the helper", ctx do
    Agent.update(ctx.mode, fn _ -> :overrun end)

    params = %{
      "split" => "development",
      "retain_artifacts" => true,
      "assurance_basis" => "immutable_deployment",
      "assurance_ref" => "fixture:budget-overrun"
    }

    assert {:ok, run} =
             Runs.propose(ctx.scope, ctx.deployment.id, params, Gateway.revision())

    on_exit(fn -> File.rm_rf!(Path.join(System.tmp_dir!(), "ixway-local-trial-" <> run.id)) end)

    assert {:ok, _} =
             Runs.approve(ctx.scope, run.id, Runs.fingerprint(run), Gateway.revision())

    assert {:ok, _} = Runs.start(ctx.scope, run.id)
    assert {:ok, %{state: "incomplete"} = result} = Runner.run(run.id, ctx.url)
    assert map_size(result.outcomes["cases"]) == 2
    assert [%{gateway_request_id: id}] = Repo.all(Step)
    assert is_binary(id)
  end

  test "only independently checked development and confirmation can issue a current production grant",
       ctx do
    runs =
      Enum.map(~w(development confirmation), fn split ->
        params = %{
          "split" => split,
          "retain_artifacts" => true,
          "assurance_basis" => "immutable_deployment",
          "assurance_ref" => "fixture:immutable-stub-only"
        }

        assert {:ok, run} =
                 Runs.propose(ctx.scope, ctx.deployment.id, params, Gateway.revision())

        on_exit(fn ->
          File.rm_rf!(Path.join(System.tmp_dir!(), "ixway-local-trial-" <> run.id))
        end)

        assert {:ok, _} =
                 Runs.approve(ctx.scope, run.id, Runs.fingerprint(run), Gateway.revision())

        assert {:ok, _} = Runs.start(ctx.scope, run.id)
        assert {:ok, %{state: "completed"} = completed} = Runner.run(run.id, ctx.url)
        completed
      end)

    assert {:ok, proposal} =
             Evidence.build(ctx.scope, Enum.map(runs, & &1.id), "ixway/qualified-helper")

    assert :ok = Evidence.validate(proposal)
    assert {:ok, key, token} = Keys.create_key(%{name: "production-helper", status: "qualified"})
    assert {:ok, grant} = Control.approve(ctx.scope, key.id, proposal)
    assert :ok = Authority.refresh_sync()
    assert {:ok, %{grant: %{id: id}}} = Authority.lookup(key.id)
    assert id == grant.id
    body = Helper.body("dev-a", "ixway/qualified-helper")

    assert {:ok, %{status: 200}} =
             Req.post(ctx.url <> "/v1/chat/completions",
               json: body,
               headers: [{"authorization", "Bearer " <> token}, {"accept", "application/json"}],
               retry: false
             )

    assert {:ok, %{status: 403}} =
             Req.post(ctx.url <> "/v1/chat/completions",
               json: Map.put(body, "temperature", 0.2),
               headers: [{"authorization", "Bearer " <> token}, {"accept", "application/json"}],
               retry: false
             )

    assert {:error, :revision_conflict} = Control.approve(ctx.scope, key.id, proposal)
    [run | _] = runs
    [case_id | _] = Helper.cases(run.payload["split"])
    File.write!(Path.join([run.outcomes["artifact_root"], case_id, "report.json"]), "{}")
    assert {:error, :task_evidence_unavailable} = Evidence.validate(proposal)
    assert :ok = Authority.refresh_sync()
    assert {:error, _} = Authority.lookup(key.id)
  end
end
