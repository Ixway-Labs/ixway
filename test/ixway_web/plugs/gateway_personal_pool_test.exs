defmodule IxwayWeb.Plugs.GatewayPersonalPoolTest do
  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Accounts.Scope
  alias Ixway.Bench.StubProvider
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Dispatch, Intent, KeyCache, Keys, ProfileAccess, Registry, Router}
  alias Ixway.Harness
  alias Ixway.Observe
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Subscriptions.Usage
  alias IxwayWeb.Plugs.Gateway

  @pool "ixway/personal-pool"
  @shared "ixway/shared-pool"
  @model "personal-pool-model"
  @alias "personal-pool-alias"

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    owner = Ixway.AccountsFixtures.user_fixture()
    other = Ixway.AccountsFixtures.user_fixture(%{role: "owner"})
    backend_id = "personal-pool-" <> Ecto.UUID.generate()
    target = %{backend: backend_id, model: @model}

    backend = %{
      id: backend_id,
      provider: :anthropic,
      dialect: :anthropic,
      engine: :cloud,
      base_url: StubProvider.start(notify: self()),
      models: [@model],
      auth: {:api_key, "synthetic-personal-pool"},
      subscription: %{"quota" => "optional"}
    }

    profile = %{
      name: @pool,
      capability: :standard,
      targets: [target],
      subscription_pool: %{
        "type" => "anthropic:subscription",
        "scope" => "user",
        "scope_id" => owner.id
      },
      strategy: {Ixway.Gateway.Routing.Pool, [objective: "round_robin"]},
      mode: :enforce,
      pin: false
    }

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [backend],
      aliases: [%{name: @alias, targets: [target]}],
      baseline: nil,
      raw_capture: false,
      intents: [profile],
      declared_capabilities: [
        %{backend: backend_id, model: @model, class: :standard, capabilities: [:completion]}
      ]
    )

    Registry.reload()
    {owner_key, owner_token} = personal_key(owner)
    {other_key, other_token} = personal_key(other)

    {:ok, service, service_token} =
      Keys.create_key(Scope.for_user(owner), %{
        name: Ecto.UUID.generate(),
        custody_kind: "service",
        service_custodian_user_id: owner.id
      })

    {:ok, system, system_token} = Keys.create_key(%{name: Ecto.UUID.generate()})

    on_exit(fn ->
      Observe.sync()
      KeyCache.invalidate_key(service.id)
      KeyCache.invalidate_key(system.id)
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    %{
      owner: owner,
      other: other,
      owner_key: owner_key,
      other_key: other_key,
      owner_token: owner_token,
      other_token: other_token,
      service_token: service_token,
      system_token: system_token,
      backend_id: backend_id,
      profile: profile,
      target: target
    }
  end

  defp personal_key(user, attrs \\ %{}) do
    {:ok, key, token} =
      Keys.create_key(Scope.for_user(user), Map.put_new(attrs, :name, Ecto.UUID.generate()))

    on_exit(fn -> KeyCache.invalidate_key(key.id) end)
    {key, token}
  end

  defp discover(token) do
    response =
      conn(:get, "/v1/models")
      |> put_req_header("x-ixway-key", token)
      |> Gateway.call([])

    assert response.status == 200
    Jason.decode!(response.resp_body)
  end

  defp request(token, model, headers \\ []) do
    conn(
      :post,
      "/v1/messages",
      Jason.encode!(%{
        "model" => model,
        "max_tokens" => 100,
        "messages" => [%{"role" => "user", "content" => "Hello"}]
      })
    )
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-ixway-key", token)
    |> then(fn conn ->
      Enum.reduce(headers, conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
    end)
    |> Gateway.call([])
  end

  defp share(ctx) do
    shared = %{
      ctx.profile
      | name: @shared,
        subscription_pool: %{
          "type" => "anthropic:subscription",
          "scope" => "organization",
          "scope_id" => nil
        }
    }

    config = Application.fetch_env!(:ixway, Ixway.Gateway)

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(config, :intents, [ctx.profile, shared])
    )

    Registry.reload()
  end

  defp wait_for_queue(id),
    do: Ixway.TestSync.await(Dispatch, fn -> Dispatch.snapshot(id).queued == 1 end)

  defp hold_capacity(id) do
    assert {:ok, _} =
             Settings.put("routing.dispatch", %{
               id => %{"limit" => 1, "queue_limit" => 4, "wait_ms" => 2000}
             })

    on_exit(fn -> SettingsCache.delete("routing.dispatch") end)
    {:ok, lease, 0} = Dispatch.acquire(id, :interactive, 0)
    lease
  end

  test "the owner's existing personal key discovers and uses its pool without manual grants",
       ctx do
    assert ctx.owner_key.allowed_intents == nil
    body = discover(ctx.owner_token)
    ids = Enum.map(body["data"], & &1["id"])
    assert @pool in ids
    assert @model in ids
    assert @alias in ids
    assert request(ctx.owner_token, @pool).status == 200
    assert_receive {:stub_hit, "happy-json", _}

    for token <- [ctx.other_token, ctx.service_token, ctx.system_token] do
      ids = token |> discover() |> Map.fetch!("data") |> Enum.map(& &1["id"])
      refute @pool in ids
      refute @model in ids
      refute @alias in ids
      assert request(token, @pool).status == 403
    end

    refute_receive {:stub_hit, _, _}, 30
  end

  test "direct models, aliases, asserted identities and privileged accounts cannot bypass scope",
       ctx do
    assert ctx.other.role == "owner"

    for model <- [@pool, @model, @alias] do
      response =
        request(ctx.other_token, model, [
          {"x-ixway-user", ctx.owner.id},
          {"x-ixway-owner-user-id", ctx.owner.id}
        ])

      assert response.status == 403
      assert Jason.decode!(response.resp_body)["error"]["type"] == "permission_error"
    end

    refute_receive {:stub_hit, _, _}, 30
  end

  test "an allowlist or default naming someone else's pool grants no access or disclosure", ctx do
    {key, token} = personal_key(ctx.other, %{allowed_intents: [@pool], default_intent: @pool})
    body = discover(token)
    assert body["data"] == []
    assert body["ixway_client"]["allowed_profiles"] == []
    assert body["ixway_client"]["default_profile"]["status"] == "unavailable"
    refute Jason.encode!(body) =~ @pool
    assert request(token, @pool).status == 403
    assert request(token, @model).status == 403
    assert {:ok, %{"data" => []}} = Usage.snapshot(key)
    refute_receive {:stub_hit, _, _}, 30
  end

  test "personal ownership does not override an explicit key profile restriction", ctx do
    {_key, token} = personal_key(ctx.owner, %{allowed_intents: []})
    assert discover(token)["data"] == []
    assert request(token, @pool).status == 403
    refute_receive {:stub_hit, _, _}, 30
  end

  test "a harness offers and mints the owner's pool without exposing it to another actor", ctx do
    project = Project.default_id()
    owner_scope = Scope.for_user(ctx.owner)
    other_scope = Scope.for_user(ctx.other)

    assert Enum.any?(
             Harness.available_models(owner_scope, project, "anthropic"),
             &(&1["id"] == @pool)
           )

    refute Enum.any?(
             Harness.available_models(other_scope, project, "anthropic"),
             &(&1["id"] == @pool)
           )

    attrs = %{
      name: "personal-harness",
      project_id: project,
      dialect: "anthropic",
      model: @pool,
      base_url: "http://127.0.0.1:4000"
    }

    assert {:error, {:invalid, :model, _}} = Harness.create_bundle(other_scope, attrs)

    assert {:error, {:invalid, :model, _}} =
             Harness.create_bundle(owner_scope, Map.put(attrs, :custody_kind, "service"))

    assert {:ok, bundle} = Harness.create_bundle(owner_scope, attrs)
    on_exit(fn -> KeyCache.invalidate_key(bundle.model_key.id) end)
    assert bundle.model_key.owner_user_id == ctx.owner.id
    assert bundle.model_key.allowed_intents == [@pool]
    assert request(bundle.model_token, @pool).status == 200
    assert_receive {:stub_hit, "happy-json", _}
  end

  test "router tools require finite personal authority rather than caller-supplied owner fields",
       ctx do
    assert {:ok, _} = Router.route(@pool, virtual_key_id: ctx.owner_key.id)

    assert {:error, :profile_forbidden} =
             Router.route(@pool,
               virtual_key_id: ctx.other_key.id,
               routing_features: %{owner_user_id: ctx.owner.id}
             )

    assert {:error, :profile_forbidden} = Router.preview(@pool, [])
    assert {:error, :profile_forbidden} = Router.route(@model, virtual_key_id: ctx.other_key.id)
    assert {:error, :profile_forbidden} = Router.route(@alias, virtual_key_id: ctx.other_key.id)
    KeyCache.invalidate_key(ctx.owner_key.id)
    assert {:error, :profile_forbidden} = Router.route(@pool, virtual_key_id: ctx.owner_key.id)
    assert {:error, :profile_forbidden} = Router.route(@model, virtual_key_id: ctx.owner_key.id)
  end

  test "explicit shared pools remain available while the same connection's personal pool is private",
       ctx do
    share(ctx)
    ids = ctx.other_token |> discover() |> Map.fetch!("data") |> Enum.map(& &1["id"])
    assert @shared in ids
    assert @model in ids
    assert @alias in ids
    refute @pool in ids
    assert request(ctx.other_token, @shared).status == 200
    assert_receive {:stub_hit, "happy-json", _}
    assert request(ctx.other_token, @alias).status == 200
    assert_receive {:stub_hit, "happy-json", _}
    assert request(ctx.other_token, @pool).status == 403
    refute_receive {:stub_hit, _, _}, 30

    {restricted, _token} = personal_key(ctx.other, %{allowed_intents: [@pool]})
    assert {:error, :profile_forbidden} = ProfileAccess.authorize_target(ctx.target, restricted)
    assert {:ok, %{"data" => []}} = Usage.snapshot(restricted)
  end

  test "subscription usage follows personal access without hiding unknown measurements", ctx do
    assert {:ok, %{"data" => [_]}} = Usage.snapshot(ctx.owner_key)
    assert {:ok, %{"data" => []}} = Usage.snapshot(ctx.other_key)
    share(ctx)
    assert {:ok, %{"data" => [_]}} = Usage.snapshot(ctx.other_key)
  end

  test "a different project's shared profile cannot publish a private target to this project's keys",
       ctx do
    profile = Intent.from_config!(%{ctx.profile | name: @shared, subscription_pool: nil})
    original = Registry.snapshot().project_intents
    on_exit(fn -> Registry.put_project_intents(original) end)

    Registry.put_project_intents(%{
      @shared => %{intent: profile, project_id: Ecto.UUID.generate()}
    })

    assert {:error, :profile_forbidden} =
             ProfileAccess.authorize_target(ctx.target, ctx.other_key)

    assert {:ok, %{"data" => []}} = Usage.snapshot(ctx.other_key)
    assert request(ctx.other_token, @model).status == 403
    refute_receive {:stub_hit, _, _}, 30
  end

  test "personal target ownership retains the private profile's project boundary", ctx do
    config = Application.fetch_env!(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(config, :intents, []))
    Registry.reload()
    original = Registry.snapshot().project_intents
    on_exit(fn -> Registry.put_project_intents(original) end)

    Registry.put_project_intents(%{
      @pool => %{intent: Intent.from_config!(ctx.profile), project_id: Ecto.UUID.generate()}
    })

    assert {:error, :profile_forbidden} =
             ProfileAccess.authorize_target(ctx.target, ctx.owner_key)

    assert {:ok, %{"data" => []}} = Usage.snapshot(ctx.owner_key)
    refute @pool in Enum.map(discover(ctx.owner_token)["data"], & &1["id"])
    assert request(ctx.owner_token, @model).status == 403
    refute_receive {:stub_hit, _, _}, 30
  end

  test "pool ownership changed during a capacity wait is checked before provider dispatch", ctx do
    lease = hold_capacity(ctx.backend_id)
    task = Task.async(fn -> request(ctx.owner_token, @pool) end)
    wait_for_queue(ctx.backend_id)
    changed = put_in(ctx.profile, [:subscription_pool, "scope_id"], ctx.other.id)
    config = Application.fetch_env!(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(config, :intents, [changed]))
    Registry.reload()
    Dispatch.release(lease)
    assert Task.await(task).status == 403
    refute_receive {:stub_hit, _, _}, 30
  end

  test "withdrawing explicit sharing while a direct model waits cannot spend a private pool",
       ctx do
    share(ctx)
    lease = hold_capacity(ctx.backend_id)
    task = Task.async(fn -> request(ctx.other_token, @model) end)
    wait_for_queue(ctx.backend_id)
    config = Application.fetch_env!(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(config, :intents, [ctx.profile]))
    Registry.reload()
    Dispatch.release(lease)
    assert Task.await(task).status == 403
    refute_receive {:stub_hit, _, _}, 30
  end

  test "removing a personal pool while its owner waits revokes the queued profile", ctx do
    lease = hold_capacity(ctx.backend_id)
    task = Task.async(fn -> request(ctx.owner_token, @pool) end)
    wait_for_queue(ctx.backend_id)
    config = Application.fetch_env!(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(config, :intents, []))
    Registry.reload()
    Dispatch.release(lease)
    assert Task.await(task).status == 403
    refute_receive {:stub_hit, _, _}, 30
  end
end
