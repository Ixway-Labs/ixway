defmodule IxwayWeb.Plugs.GatewayModelSettingsTest do
  @moduledoc """
  A model's own settings on a backend, end to end (ADR-0272): its concurrency
  cap diverts like the backend's `max_parallel`, and its reasoning default
  reaches the attempt's upstream body only when the client stated none —
  per dialect, on the translated path too, and never in what identity hashes.
  """

  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures
  import Plug.Conn
  import Plug.Test

  alias Ixway.Accounts.Scope
  alias Ixway.Bench.StubProvider
  alias Ixway.Execution
  alias Ixway.Gateway.{Capability, InFlight, Keys, Registry, WaitEstimate}
  alias Ixway.Observe
  alias Ixway.Observe.{CaptureBody, RawCapture, RequestRecord}
  alias Ixway.OpenAIStubProvider
  alias IxwayWeb.Plugs.Gateway

  @model "claude-settings-test"

  setup do
    on_exit(fn -> Observe.sync() end)
    Ixway.GlobalState.isolate()
    WaitEstimate.reset()
    Capability.reset()
    on_exit(&WaitEstimate.reset/0)
    on_exit(&Capability.reset/0)

    original = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} =
      Keys.create_key(%{name: "settings-#{System.unique_integer([:positive])}"})

    Keys.warm_cache()
    %{token: token}
  end

  defp configure!(backends, aliases \\ []) do
    Application.put_env(:ixway, Ixway.Gateway,
      backends: backends,
      aliases: aliases,
      baseline: nil,
      raw_capture: true
    )

    Registry.reload()
  end

  defp post(token, path, body) do
    session = "settings-#{System.unique_integer([:positive])}"

    conn =
      conn(:post, path, body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("x-ixway-session-id", session)
      |> Gateway.call([])

    {conn, session}
  end

  defp settled(session) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
  end

  defp anthropic_body(extra \\ %{}) do
    Jason.encode!(
      Map.merge(
        %{
          "model" => @model,
          "max_tokens" => 8192,
          "stream" => false,
          "messages" => [%{"role" => "user", "content" => "hi"}]
        },
        extra
      )
    )
  end

  defp anthropic_backend(id, url, settings, extra \\ %{}) do
    Map.merge(
      %{
        id: id,
        dialect: :anthropic,
        engine: :cloud,
        base_url: url,
        auth: :none,
        models: [@model],
        model_settings: %{@model => settings}
      },
      extra
    )
  end

  defp project_token!(owner, observe_only) do
    slug = "settings-#{System.unique_integer([:positive])}"
    {:ok, project} = Execution.create_project(%{slug: slug, name: slug})

    {:ok, project} =
      Execution.update_envelope(
        owner,
        project.id,
        %{"observe_only" => observe_only},
        project.revision
      )

    name = "settings-key-#{System.unique_integer([:positive])}"
    {:ok, _key, token} = Keys.create_key(%{name: name, project_id: project.id})
    token
  end

  defp upstream_body do
    assert_receive {:stub_hit, _scenario, %{body: upstream}}
    Jason.decode!(upstream)
  end

  describe "a per-model concurrency cap" do
    setup do
      capped = StubProvider.start(always: "happy-json")
      other = StubProvider.start(always: "happy-json")

      configure!(
        [
          anthropic_backend("capped", capped, %{max_in_flight: 2}, %{priority: 10}),
          anthropic_backend("other", other, %{}, %{priority: 20})
        ],
        [
          %{
            name: "settings-capped",
            targets: [%{backend: "capped", model: @model}, %{backend: "other", model: @model}]
          }
        ]
      )

      :ok
    end

    defp capped_request(token) do
      post(token, "/v1/messages", anthropic_body(%{"model" => "settings-capped"}))
    end

    test "under the cap the model serves", %{token: token} do
      held = InFlight.checkout("capped", nil, @model)
      {conn, session} = capped_request(token)
      assert conn.status == 200
      assert settled(session).backend_id == "capped"
      InFlight.checkin(held)
    end

    test "a third request with a cap of two diverts like a backend at capacity", %{
      token: token
    } do
      leases = for _ <- 1..2, do: InFlight.checkout("capped", nil, @model)

      {conn, session} = capped_request(token)
      assert conn.status == 200

      row = settled(session)
      assert row.backend_id == "other"
      outcomes = Enum.map(row.routing_decision["attempts"], & &1["outcome"])

      assert %{"kind" => "diverted_model", "inflight" => 2, "limit" => 2} in outcomes

      # The backend itself had room: only the model was at its cap.
      refute Enum.any?(outcomes, &(&1["kind"] == "diverted"))
      Enum.each(leases, &InFlight.checkin/1)
    end

    test "another model on the same backend is not held by the cap", %{token: token} do
      for _ <- 1..2, do: InFlight.checkout("capped", nil, "some-other-model")
      {conn, session} = capped_request(token)
      assert conn.status == 200
      assert settled(session).backend_id == "capped"
    end

    test "the count is released on completion and when the holder crashes", %{token: token} do
      {conn, _session} = capped_request(token)
      assert conn.status == 200
      assert InFlight.model_depth("capped", @model) == 0

      parent = self()

      pid =
        spawn(fn ->
          InFlight.checkout("capped", nil, @model)
          send(parent, :held)
          receive do: (:never -> :ok)
        end)

      assert_receive :held
      assert InFlight.model_depth("capped", @model) == 1

      # Checkout asks InFlight to watch the holder with a cast. Let it land, so
      # its monitor exists before the kill and the :DOWN precedes get_state.
      _ = :sys.get_state(InFlight)

      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      _ = :sys.get_state(InFlight)
      assert InFlight.model_depth("capped", @model) == 0
    end
  end

  describe "a reasoning default on Anthropic Messages" do
    setup do
      stub = StubProvider.start(always: "happy-json", notify: self())

      configure!([
        anthropic_backend("anthropic", stub, %{
          reasoning_effort: "medium",
          thinking: :enabled,
          thinking_budget: 4096
        })
      ])

      :ok
    end

    test "is applied when the request states none, and identity hashes the client's bytes",
         %{token: token} do
      client = anthropic_body()
      {conn, session} = post(token, "/v1/messages", client)
      assert conn.status == 200

      upstream = upstream_body()
      assert upstream["thinking"] == %{"type" => "enabled", "budget_tokens" => 4096}
      assert upstream["output_config"] == %{"effort" => "medium"}
      assert Map.drop(upstream, ["thinking", "output_config"]) == Jason.decode!(client)

      row = settled(session)

      assert row.routing_decision["feature_values"]["reasoning_default"] == %{
               "applied" => %{
                 "effort" => "medium",
                 "thinking" => "enabled",
                 "budget_tokens" => 4096
               }
             }

      capture = Repo.one!(from c in RawCapture, where: c.gateway_request_id == ^row.id)
      assert CaptureBody.request_body(capture) == client
    end

    test "never overrides a thinking block the client sent", %{token: token} do
      client = anthropic_body(%{"thinking" => %{"type" => "disabled"}})
      {conn, session} = post(token, "/v1/messages", client)
      assert conn.status == 200

      upstream = upstream_body()
      assert upstream["thinking"] == %{"type" => "disabled"}
      refute Map.has_key?(upstream, "output_config")

      assert settled(session).routing_decision["feature_values"]["reasoning_default"] ==
               %{"skipped" => "client_set"}
    end

    test "is skipped with the reason when the body cannot carry thinking", %{token: token} do
      {conn, session} = post(token, "/v1/messages", anthropic_body(%{"max_tokens" => 2048}))
      assert conn.status == 200

      upstream = upstream_body()
      refute Map.has_key?(upstream, "thinking")
      refute Map.has_key?(upstream, "output_config")

      assert settled(session).routing_decision["feature_values"]["reasoning_default"] ==
               %{"skipped" => "max_tokens_at_or_below_budget"}
    end

    test "is withheld from an observe-only key and applied for an ordinary one" do
      owner = Scope.for_user(user_fixture(%{role: "owner"}))
      observed = project_token!(owner, true)
      ordinary = project_token!(owner, false)

      {conn, session} = post(observed, "/v1/messages", anthropic_body())
      assert conn.status == 200
      upstream = upstream_body()
      refute Map.has_key?(upstream, "thinking")
      refute Map.has_key?(upstream, "output_config")

      assert settled(session).routing_decision["feature_values"]["reasoning_default"] ==
               %{"skipped" => "observe_only"}

      {conn, _session} = post(ordinary, "/v1/messages", anthropic_body())
      assert conn.status == 200
      assert upstream_body()["thinking"] == %{"type" => "enabled", "budget_tokens" => 4096}
    end

    test "is skipped beside a temperature thinking refuses", %{token: token} do
      {_conn, session} = post(token, "/v1/messages", anthropic_body(%{"temperature" => 0.2}))
      refute Map.has_key?(upstream_body(), "thinking")

      assert settled(session).routing_decision["feature_values"]["reasoning_default"] ==
               %{"skipped" => "temperature_set"}
    end
  end

  describe "a reasoning default on OpenAI Chat and Responses" do
    setup do
      chat = OpenAIStubProvider.start(notify: self())
      responses = OpenAIStubProvider.start(always: "responses-json", notify: self())

      configure!([
        %{
          id: "chat",
          dialect: :openai_chat,
          engine: :cloud,
          base_url: chat,
          auth: :none,
          models: ["gpt-settings"],
          model_settings: %{"gpt-settings" => %{reasoning_effort: "low"}}
        },
        %{
          id: "responses",
          dialect: :responses,
          engine: :cloud,
          base_url: responses,
          auth: :none,
          models: ["gpt-settings-responses"],
          model_settings: %{"gpt-settings-responses" => %{reasoning_effort: "high"}}
        }
      ])

      :ok
    end

    defp openai_upstream do
      assert_receive {:openai_stub_hit, _scenario, %{body: upstream}}
      Jason.decode!(upstream)
    end

    test "Chat carries reasoning_effort, and a client's own is left alone", %{token: token} do
      body = %{"model" => "gpt-settings", "messages" => [%{"role" => "user", "content" => "hi"}]}

      {conn, _session} = post(token, "/v1/chat/completions", Jason.encode!(body))
      assert conn.status == 200
      assert openai_upstream()["reasoning_effort"] == "low"

      {_conn, session} =
        post(
          token,
          "/v1/chat/completions",
          Jason.encode!(Map.put(body, "reasoning_effort", "high"))
        )

      assert openai_upstream()["reasoning_effort"] == "high"

      assert settled(session).routing_decision["feature_values"]["reasoning_default"] ==
               %{"skipped" => "client_set"}
    end

    test "Responses carries reasoning.effort", %{token: token} do
      body = %{"model" => "gpt-settings-responses", "input" => "hi"}
      {conn, session} = post(token, "/v1/responses", Jason.encode!(body))
      assert conn.status == 200
      assert openai_upstream()["reasoning"] == %{"effort" => "high"}

      assert settled(session).routing_decision["feature_values"]["reasoning_default"] ==
               %{"applied" => %{"effort" => "high"}}
    end
  end

  describe "a reasoning default on the translated path" do
    test "thinking reaches an Anthropic provider as ReqLLM's thinking option", %{token: token} do
      stub = StubProvider.start(always: "happy-json", notify: self())

      configure!([
        %{
          id: "anthropic-translated",
          provider: :anthropic,
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: :none,
          models: ["claude-sonnet-4-5"],
          model_settings: %{
            "claude-sonnet-4-5" => %{thinking: :enabled, thinking_budget: 2048}
          }
        }
      ])

      body = %{
        "model" => "claude-sonnet-4-5",
        "max_tokens" => 8192,
        "messages" => [%{"role" => "user", "content" => "hi"}]
      }

      {conn, session} = post(token, "/v1/chat/completions", Jason.encode!(body))
      assert conn.status == 200

      assert upstream_body()["thinking"] == %{"type" => "enabled", "budget_tokens" => 2048}

      assert settled(session).routing_decision["feature_values"]["reasoning_default"] ==
               %{"applied" => %{"thinking" => "enabled", "budget_tokens" => 2048}}
    end

    test "effort reaches an OpenAI provider through the client's own spelling", %{token: token} do
      stub = OpenAIStubProvider.start(notify: self())

      configure!([
        %{
          id: "openai-translated",
          provider: :openai,
          dialect: :openai_chat,
          engine: :cloud,
          base_url: stub,
          auth: :none,
          models: ["o3"],
          model_settings: %{"o3" => %{reasoning_effort: "medium"}}
        }
      ])

      {conn, _session} = post(token, "/v1/messages", anthropic_body(%{"model" => "o3"}))
      assert conn.status == 200

      assert_receive {:openai_stub_hit, _scenario, %{body: upstream}}
      assert Jason.decode!(upstream)["reasoning_effort"] == "medium"
    end

    test "thinking is skipped where the wire cannot carry it", %{token: token} do
      stub = OpenAIStubProvider.start(notify: self())

      configure!([
        %{
          id: "chat-thinking",
          dialect: :openai_chat,
          engine: :cloud,
          base_url: stub,
          auth: :none,
          models: ["gpt-thinking"],
          model_settings: %{"gpt-thinking" => %{thinking: :disabled}}
        }
      ])

      body = %{"model" => "gpt-thinking", "messages" => [%{"role" => "user", "content" => "hi"}]}
      {_conn, session} = post(token, "/v1/chat/completions", Jason.encode!(body))

      assert_receive {:openai_stub_hit, _scenario, %{body: upstream}}
      refute Map.has_key?(Jason.decode!(upstream), "thinking")

      assert settled(session).routing_decision["feature_values"]["reasoning_default"] ==
               %{"skipped" => "thinking_not_expressible"}
    end
  end
end
