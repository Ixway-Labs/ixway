defmodule IxwayWeb.Plugs.GatewayEconomicAdmissionTest do
  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Dispatch, EconomicAdmission, InternalAuth, Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.Operator.{Settings, SettingsCache}
  alias IxwayWeb.Plugs.Gateway

  setup do
    stub = StubProvider.start(notify: self(), always: "happy-json")
    gateway = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "economic-stub",
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: :none,
          models: ["claude-economic-test"],
          priority: 10
        }
      ],
      aliases: [],
      intents: [],
      declared_capabilities: [],
      intent_mappings: [],
      baseline: nil,
      raw_capture: true
    )

    Registry.reload()
    EconomicAdmission.reset()
    :ok = EconomicAdmission.put(artifact(), evidence())

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, gateway)
      Registry.reload()
      EconomicAdmission.reset()
    end)

    :ok
  end

  test "economic refusal is a durable non-529 decision and never reaches upstream" do
    name = "economic-key-#{System.unique_integer([:positive])}"
    {:ok, _key, token} = Keys.create_key(%{name: name})
    session = "economic-session-#{System.unique_integer([:positive])}"

    body =
      Jason.encode!(%{
        "model" => "claude-economic-test",
        "max_tokens" => 32,
        "stream" => false,
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    conn =
      conn(:post, "/v1/messages", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)
      |> put_req_header("x-ixway-session-id", session)
      |> put_req_header("x-ixway-priority", "batch")
      |> Gateway.call([])

    assert conn.status == 403
    refute conn.status == 529
    refute_receive {:stub_hit, _, _}

    Observe.sync()
    row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
    assert row.economic_admission["verdict"] == "refuse"
    assert row.economic_admission["artifact_generation"] == "gateway-economic-v1"
  end

  defp artifact do
    %{
      generation: "gateway-economic-v1",
      objective: :weighted_slo_breach_cost,
      expires_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
      coefficients: %{base: 10.0, inflight: 0.0, input_tokens: 0.0},
      class_weights: %{critical: 1.0, interactive: 1.0, batch: 1.0},
      queue_threshold: 2.0,
      refuse_threshold: 4.0,
      queue_ms: 10
    }
  end

  test "bounded capacity rejection never dispatches and records a structured outcome" do
    EconomicAdmission.reset()
    Settings.put("routing.dispatch", %{"economic-stub" => %{"limit" => 1, "wait_ms" => 0}})
    on_exit(fn -> SettingsCache.delete("routing.dispatch") end)
    {:ok, lease, 0} = Dispatch.acquire("economic-stub", :interactive, 0)

    {:ok, _key, token} =
      Keys.create_key(%{name: "capacity-key-#{System.unique_integer([:positive])}"})

    session = "capacity-session-#{System.unique_integer([:positive])}"

    body =
      Jason.encode!(%{
        "model" => "claude-economic-test",
        "max_tokens" => 32,
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    response =
      try do
        conn(:post, "/v1/messages", body)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-api-key", token)
        |> put_req_header("x-ixway-session-id", session)
        |> put_req_header("x-ixway-batch-attempt", "capacity-proof")
        |> Gateway.call([])
      after
        Dispatch.release(lease)
      end

    assert response.status == 429

    assert get_resp_header(response, "x-ixway-dispatch-rejected") == [
             InternalAuth.dispatch_receipt("capacity-proof")
           ]

    refute_receive {:stub_hit, _, _}
    Observe.sync()
    row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
    assert [%{"outcome" => %{"kind" => "capacity"}}] = row.routing_decision["attempts"]
  end

  defp evidence do
    %{
      accepted: true,
      latency_model_accepted: true,
      split: :session,
      objective_score: 0.7,
      baseline_score: 0.5,
      strata: [
        %{depth: 0, samples: 100},
        %{depth: 1, samples: 100},
        %{depth: 2, samples: 100}
      ]
    }
  end
end
