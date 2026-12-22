defmodule IxwayWeb.Plugs.GatewayObserveOnlyTest do
  @moduledoc """
  ADR-0271: a key in an observe-only project passes requests through
  unmodified — no routing default (an organization override included), no
  shaping, no prompt-cache placement, no response cache — while failover and
  a profile the client names itself still apply. Each case runs the same
  request on an ordinary key too, so the modifier is shown to be armed.

  `async: false`: the gateway topology, the shaping switch, the cache
  settings and the routing-policy table are node-global.
  """

  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures
  import Plug.Conn
  import Plug.Test

  alias Ixway.Accounts.Scope
  alias Ixway.Bench.StubProvider
  alias Ixway.Execution
  alias Ixway.Gateway.{Key, KeyCache, Keys, Registry, RoutingPolicy}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.{PromptCache, SemanticCache, ShapingSettings}
  alias Ixway.Shape.{Cache, Sessions}
  alias IxwayWeb.Plugs.Gateway

  defmodule Embedder do
    @behaviour Ixway.SemanticCache.Embedder

    @impl true
    def embed(_text), do: {:ok, [1.0], %{cost_micro: 3, artifact_generation: "test-v1"}}
  end

  setup do
    stub = StubProvider.start(notify: self(), always: "happy-json")
    down = StubProvider.start(always: "error-529")

    originals =
      for app_key <- [Ixway.Gateway, PromptCache, SemanticCache, Ixway.Shape],
          do: {app_key, Application.get_env(:ixway, app_key)}

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "observe-down",
          dialect: :anthropic,
          engine: :cloud,
          base_url: down,
          auth: :none,
          models: ["observe-failover"],
          priority: 5
        },
        %{
          id: "observe-stub",
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: :none,
          models: ["observe-asked", "observe-routed", "observe-failover"],
          priority: 10
        }
      ],
      aliases: [],
      intents: [
        %{
          name: "ixway/observe-default",
          capability: :standard,
          targets: [%{backend: "observe-stub", model: "observe-routed"}]
        }
      ],
      declared_capabilities: [
        %{
          backend: "observe-stub",
          model: "observe-asked",
          class: :standard,
          capabilities: [:completion, :tools]
        },
        %{
          backend: "observe-stub",
          model: "observe-routed",
          class: :standard,
          capabilities: [:completion, :tools]
        }
      ],
      intent_mappings: [],
      baseline: nil,
      raw_capture: true
    )

    Application.put_env(:ixway, PromptCache,
      enabled: true,
      evidence_override: true,
      provider_limit: 4
    )

    Application.put_env(:ixway, SemanticCache,
      enabled: true,
      evidence_override: true,
      version: "observe-only-test-v1",
      threshold: 0.99,
      lookup_timeout_ms: 25,
      max_candidates: 8,
      embedder: Embedder
    )

    Application.put_env(:ixway, Ixway.Shape, families: [Ixway.ShapeTestFamily])
    ShapingSettings.enable()
    Registry.reload()
    Cache.clear()
    Sessions.reset()
    PromptCache.Sessions.reset()
    SemanticCache.reset()
    RoutingPolicy.ensure_table()
    RoutingPolicy.reset()

    on_exit(fn ->
      Observe.sync()
      Enum.each(originals, fn {app_key, value} -> Application.put_env(:ixway, app_key, value) end)
      Registry.reload()
      Cache.clear()
      Sessions.reset()
      PromptCache.Sessions.reset()
      SemanticCache.reset()
      ShapingSettings.reset()
      RoutingPolicy.reset()
    end)

    owner = Scope.for_user(user_fixture(%{role: "owner"}))
    {observed, observed_token} = key!(project!(owner, true))
    {ordinary, ordinary_token} = key!(project!(owner, false))

    %{
      owner: owner,
      observed: observed,
      observed_token: observed_token,
      ordinary: ordinary,
      ordinary_token: ordinary_token
    }
  end

  defp project!(owner, observe_only) do
    slug = "observe-#{System.unique_integer([:positive])}"
    {:ok, project} = Execution.create_project(%{slug: slug, name: slug})

    {:ok, project} =
      Execution.update_envelope(
        owner,
        project.id,
        %{"observe_only" => observe_only},
        project.revision
      )

    project
  end

  defp key!(project) do
    name = "observe-key-#{System.unique_integer([:positive])}"
    {:ok, key, token} = Keys.create_key(%{name: name, project_id: project.id})
    {key, token}
  end

  test "the key projection carries the project's switch and follows a toggle", ctx do
    assert {:ok, key} = Keys.authenticate(ctx.observed_token)
    assert Key.observe_only?(key)
    assert {:ok, key} = Keys.authenticate(ctx.ordinary_token)
    refute Key.observe_only?(key)

    project = Repo.get!(Execution.Project, ctx.ordinary.project_id)

    {:ok, _} =
      Execution.update_envelope(
        ctx.owner,
        project.id,
        %{"observe_only" => true},
        project.revision
      )

    KeyCache.await_idle()
    assert {:ok, key} = Keys.authenticate(ctx.ordinary_token)
    assert Key.observe_only?(key)
  end

  test "an organization's enforced default does not displace the requested model", ctx do
    RoutingPolicy.replace_all(Enum.map([ctx.observed, ctx.ordinary], &policy_entry/1))

    session = session()
    conn = request(ctx.observed_token, body("observe-asked"), session)
    assert conn.status == 200
    assert get_resp_header(conn, "x-ixway-resolved-model") == ["observe-asked"]

    row = settled(session)
    assert row.routing_decision["resolved_via"] == "explicit"
    assert row.routing_decision["constraints"]["observe_only"] == true

    conn = request(ctx.ordinary_token, body("observe-asked"), session())
    assert get_resp_header(conn, "x-ixway-resolved-model") == ["observe-routed"]
  end

  test "a routing profile the client names itself is still honoured", ctx do
    conn = request(ctx.observed_token, body("ixway/observe-default"), session())
    assert conn.status == 200
    assert get_resp_header(conn, "x-ixway-resolved-model") == ["observe-routed"]
  end

  test "the body is not shaped", ctx do
    client = shapeable_body()

    assert request(ctx.observed_token, client, session()).status == 200
    assert upstream_body() == client

    session = session()
    assert request(ctx.ordinary_token, client, session).status == 200
    assert upstream_body() != client
    assert settled(session).shape_outcome == "shaped"
  end

  test "no prompt-cache marker is placed", ctx do
    client = body("observe-asked", %{"tools" => [%{"name" => "lookup", "description" => "x"}]})

    session = session()
    assert request(ctx.observed_token, client, session).status == 200
    refute get_in(Jason.decode!(upstream_body()), ["tools", Access.at(0), "cache_control"])
    row = settled(session)
    assert row.prompt_cache_arm == "passthrough"
    assert row.prompt_cache_detail["reason"] == "observe_only"

    assert request(ctx.ordinary_token, client, session()).status == 200
    assert get_in(Jason.decode!(upstream_body()), ["tools", Access.at(0), "cache_control"])
  end

  test "the response cache is neither read nor written", ctx do
    client = body("observe-asked")

    for _ <- 1..2 do
      conn = request(ctx.observed_token, client)
      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-semantic-cache") == []
      assert_receive {:stub_hit, _, _}
      SemanticCache.sync()
    end

    assert request(ctx.ordinary_token, client).status == 200
    assert_receive {:stub_hit, _, _}
    SemanticCache.sync()
    hit = request(ctx.ordinary_token, client)
    assert get_resp_header(hit, "x-ixway-semantic-cache") == ["hit"]
    refute_receive {:stub_hit, _, _}, 30
  end

  test "an upstream failure still fails over", ctx do
    session = session()
    conn = request(ctx.observed_token, body("observe-failover"), session)
    assert conn.status == 200

    row = settled(session)
    assert row.backend_id == "observe-stub"
    assert length(row.routing_decision["attempts"]) == 2
  end

  # A unit default marked to override the keys beneath it (ADR-0090), the
  # strongest an organization can impose, filled the way the projector would.
  defp policy_entry(key) do
    {key.id,
     %{
       intent: "ixway/observe-default",
       level: :unit,
       principal_id: Ecto.UUID.generate(),
       unit_id: Ecto.UUID.generate(),
       unit_path: "org/observe",
       override: true
     }}
  end

  defp session, do: "observe-session-#{System.unique_integer([:positive])}"

  defp body(model, extra \\ %{}) do
    Jason.encode!(
      Map.merge(
        %{
          "model" => model,
          "max_tokens" => 32,
          "stream" => false,
          "messages" => [%{"role" => "user", "content" => "hello"}]
        },
        extra
      )
    )
  end

  # The shaping test family collapses runs of spaces in a tool_result.
  defp shapeable_body do
    Jason.encode!(%{
      "model" => "observe-asked",
      "max_tokens" => 64,
      "stream" => false,
      "messages" => [
        %{"role" => "user", "content" => "run it"},
        %{
          "role" => "assistant",
          "content" => [%{"type" => "tool_use", "id" => "t1", "name" => "bash", "input" => %{}}]
        },
        %{
          "role" => "user",
          "content" => [
            %{"type" => "tool_result", "tool_use_id" => "t1", "content" => "a    b      c"}
          ]
        }
      ]
    })
  end

  defp request(token, body, session \\ nil) do
    conn =
      conn(:post, "/v1/messages", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)

    conn = if session, do: put_req_header(conn, "x-ixway-session-id", session), else: conn
    Gateway.call(conn, [])
  end

  defp upstream_body do
    assert_receive {:stub_hit, _scenario, %{body: upstream}}
    upstream
  end

  defp settled(session) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
  end
end
