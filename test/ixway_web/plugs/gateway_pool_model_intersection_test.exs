defmodule IxwayWeb.Plugs.GatewayPoolModelIntersectionTest do
  use Ixway.DataCase, async: false
  import Plug.Conn
  import Plug.Test
  alias Ixway.Bench.StubProvider

  alias Ixway.Gateway.{
    Capability,
    CodexAccounts,
    Dispatch,
    Keys,
    ModelCatalog,
    ProfileAccess,
    Registry,
    Router
  }

  alias Ixway.Gateway.{Subscription, SubscriptionPool, SubscriptionQuota}
  alias Ixway.Observe
  alias Ixway.Operator.{Settings, SettingsCache}
  alias IxwayWeb.Plugs.Gateway

  @pool "ixway/common-models"

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    url = StubProvider.start(notify: self())

    backends =
      for {id, plan, models} <- [
            {"intersection-pro", "pro", ["shared", "shared-two", "special"]},
            {"intersection-plus", "plus", ["shared", "shared-two"]}
          ] do
        %{
          id: id,
          provider: :openai,
          dialect: :openai_chat,
          base_url: url,
          auth: {:bearer, "synthetic-intersection"},
          models: models,
          subscription: %{"quota" => "optional", "plan" => plan}
        }
      end

    targets =
      for backend <- backends, model <- backend.models, do: %{backend: backend.id, model: model}

    config = config(backends, targets, "openai:subscription")
    install(config)
    {:ok, key, token} = Keys.create_key(%{name: @pool, allowed_intents: [@pool]})

    on_exit(fn ->
      Observe.sync()
      SettingsCache.delete("routing.dispatch")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    %{key: key, token: token, config: config}
  end

  defp config(backends, targets, type) do
    [
      backends: backends,
      aliases: [],
      baseline: nil,
      raw_capture: false,
      intents: [
        %{
          name: @pool,
          capability: :standard,
          targets: targets,
          subscription_pool: %{"type" => type, "scope" => "organization", "scope_id" => nil},
          strategy: {Ixway.Gateway.Routing.Pool, [objective: "round_robin"]},
          mode: :enforce,
          pin: false
        }
      ],
      declared_capabilities:
        for target <- targets do
          Map.merge(target, %{
            class: :standard,
            capabilities:
              if(target.model == "special", do: [:completion, :vision], else: [:completion])
          })
        end
    ]
  end

  defp install(config) do
    Application.put_env(:ixway, Ixway.Gateway, config)
    assert :ok = Registry.reload()
  end

  defp request(token, model \\ @pool) do
    conn(
      :post,
      "/v1/chat/completions",
      Jason.encode!(%{
        "model" => model,
        "messages" => [%{"role" => "user", "content" => "Intersection fixture"}]
      })
    )
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-ixway-key", token)
    |> Gateway.call([])
  end

  defp discover(token) do
    response =
      conn(:get, "/v1/models") |> put_req_header("x-ixway-key", token) |> Gateway.call([])

    assert response.status == 200
    Jason.decode!(response.resp_body)["data"]
  end

  test "mixed plans expose and dispatch only reviewed models shared by every member", ctx do
    assert {:ok, decision} = Router.route(@pool, virtual_key_id: ctx.key.id)
    assert length(decision.candidates) == 4
    assert Enum.all?(decision.candidates, &(&1.model in ~w(shared shared-two)))
    assert [%{target: %{model: "special"}, reason: :pool_model_not_shared}] = decision.excluded
    assert [entry] = discover(ctx.token)
    assert entry["id"] == @pool
    assert entry["ixway_capabilities"]["vision"]["status"] == "unsupported"
    assert request(ctx.token).status == 200
    assert_receive {:stub_hit, "happy-json", %{body: body}}
    assert Jason.decode!(body)["model"] in ~w(shared shared-two)
    assert request(ctx.token, "special").status == 403
    refute_receive {:stub_hit, _, _}, 30
  end

  test "an exhausted member and newly discovered models cannot widen the intersection", ctx do
    {:ok, plus} = Registry.backend("intersection-plus")
    SubscriptionQuota.block(plus.id, Subscription.identity(plus), 429)
    assert {:ok, decision} = Router.route(@pool, virtual_key_id: ctx.key.id)
    assert Enum.all?(decision.candidates, &(&1.model in ~w(shared shared-two)))

    for backend <- Registry.backends() do
      Registry.put_backend(%{
        backend
        | models: backend.models ++ ["future"],
          served_models: MapSet.put(backend.served_models, "future")
      })
    end

    {:ok, intent} = Registry.intent(@pool)

    assert Enum.map(SubscriptionPool.shared_targets(intent), & &1.model)
           |> Enum.uniq()
           |> Enum.sort() == ~w(shared shared-two)
  end

  test "no shared model leaves the pool undiscoverable and refuses inference", ctx do
    {:ok, plus} = Registry.backend("intersection-plus")

    Registry.put_backend(%{
      plus
      | models: ["different"],
        served_models: MapSet.new(["different"])
    })

    assert {:error, _} = Router.route(@pool, virtual_key_id: ctx.key.id)
    assert discover(ctx.token) == []
    assert request(ctx.token).status >= 400
    refute_receive {:stub_hit, _, _}, 30
  end

  test "a member losing a model while another member's request waits prevents dispatch", ctx do
    targets =
      for id <- ~w(intersection-pro intersection-plus), do: %{backend: id, model: "shared"}

    intent = %{hd(ctx.config[:intents]) | targets: targets}
    install(Keyword.put(ctx.config, :intents, [intent]))
    {:ok, plus} = Registry.backend("intersection-plus")
    SubscriptionQuota.block(plus.id, Subscription.identity(plus), 429)

    Settings.put("routing.dispatch", %{
      "intersection-pro" => %{"limit" => 1, "queue_limit" => 4, "wait_ms" => 2000}
    })

    {:ok, lease, 0} = Dispatch.acquire("intersection-pro", :interactive, 0)
    on_exit(fn -> Dispatch.release(lease) end)
    task = Task.async(fn -> request(ctx.token) end)
    Ixway.TestSync.await(Dispatch, fn -> Dispatch.snapshot("intersection-pro").queued == 1 end)

    Registry.put_backend(%{
      plus
      | models: ["different"],
        served_models: MapSet.new(["different"])
    })

    Dispatch.release(lease)
    assert Task.await(task).status >= 400
    refute_receive {:stub_hit, _, _}, 30
  end

  test "managed model policies narrow all members without a topology reload", ctx do
    ids = for _ <- 1..2, do: Ecto.UUID.generate()
    now = System.system_time(:second)

    for {id, models} <- Enum.zip(ids, [~w(shared special), ~w(shared)]) do
      CodexAccounts.put(id, %{
        revision: 1,
        state: "active",
        token_expires_at: now + 3600,
        access_token: "synthetic-intersection",
        provider_account_id: id,
        checked_at: now,
        available_models: models,
        models_checked_at: now,
        policy: %{
          "key_ids" => [ctx.key.id],
          "models" => ~w(shared special),
          "foreground_reserve_percent" => 0
        },
        quota: %{
          "allowed" => true,
          "windows" => [%{"used_percent" => 10, "reset_at" => now + 600}]
        }
      })
    end

    backends =
      for id <- ids,
          do: %{
            id: "codex-" <> id,
            codex_account_id: id,
            provider: :openai_codex,
            models: ~w(shared special)
          }

    targets =
      for backend <- backends, model <- backend.models, do: %{backend: backend.id, model: model}

    install(config(backends, targets, "openai:codex"))
    assert {:ok, decision} = Router.route(@pool, virtual_key_id: ctx.key.id)
    assert Enum.map(decision.candidates, & &1.model) == ~w(shared shared)
    assert length(decision.excluded) == 2
    assert [entry] = discover(ctx.token)
    assert entry["ixway_capabilities"]["vision"]["status"] == "unsupported"
    plus = List.last(ids)
    snapshot = CodexAccounts.get(plus)

    # A grant to only the Pro member must not widen the pool's advertised set.
    CodexAccounts.put(plus, %{
      snapshot
      | revision: 2,
        policy: %{snapshot.policy | "key_ids" => []}
    })

    assert [entry] = discover(ctx.token)
    assert entry["ixway_capabilities"]["vision"]["status"] == "unsupported"

    # The explicit account policy still constrains a provider's broader list.
    CodexAccounts.put(plus, %{
      snapshot
      | revision: 3,
        available_models: ~w(shared special),
        policy: %{snapshot.policy | "models" => ~w(shared)}
    })

    assert {:ok, decision} = Router.route(@pool, virtual_key_id: ctx.key.id)
    assert Enum.map(decision.candidates, & &1.model) == ~w(shared shared)

    CodexAccounts.put(plus, %{snapshot | revision: 4, models_checked_at: now - 901})
    assert {:error, _} = Router.route(@pool, virtual_key_id: ctx.key.id)
    assert discover(ctx.token) == []

    CodexAccounts.put(plus, snapshot |> Map.put(:revision, 5) |> Map.delete(:available_models))
    assert {:error, _} = Router.route(@pool, virtual_key_id: ctx.key.id)
    assert discover(ctx.token) == []
  end

  test "an excluded shared-pool model cannot grant access to another person's private target",
       ctx do
    private = %{
      hd(ctx.config[:intents])
      | name: "ixway/private-special",
        targets: [%{backend: "intersection-pro", model: "special"}],
        subscription_pool: %{
          "type" => "openai:subscription",
          "scope" => "user",
          "scope_id" => Ecto.UUID.generate()
        }
    }

    install(Keyword.update!(ctx.config, :intents, &[private | &1]))
    target = %{backend: "intersection-pro", model: "special"}
    assert {:error, :profile_forbidden} = ProfileAccess.authorize_target(target, ctx.key)

    ordinary = %{hd(ctx.config[:intents]) | subscription_pool: nil}
    install(Keyword.put(ctx.config, :intents, [private, ordinary]))
    assert :ok = ProfileAccess.authorize_target(target, ctx.key)
  end

  test "an ordinary routing profile retains its heterogeneous model choices", ctx do
    intent = %{hd(ctx.config[:intents]) | subscription_pool: nil}
    install(Keyword.put(ctx.config, :intents, [intent]))
    assert {:ok, decision} = Router.route(@pool, virtual_key_id: ctx.key.id)
    assert Enum.any?(decision.candidates, &(&1.model == "special"))

    assert Enum.find(ModelCatalog.entries(), &(&1["id"] == @pool))["ixway_capabilities"]["vision"][
             "status"
           ] == "partial"
  end

  test "automatic pools include newly shared models without editing the pool", ctx do
    intent = put_in(hd(ctx.config[:intents]), [:subscription_pool, "model_selection"], "all")
    install(Keyword.put(ctx.config, :intents, [intent]))
    assert {:ok, before} = Router.route(@pool, virtual_key_id: ctx.key.id)
    refute Enum.any?(before.candidates, &(&1.model == "special"))

    {:ok, plus} = Registry.backend("intersection-plus")

    Registry.put_backend(%{
      plus
      | models: plus.models ++ ["special"],
        served_models: MapSet.put(plus.served_models, "special")
    })

    # Automatic access does not invent a quality class. The existing floor
    # continues to exclude the new model on a connection without that evidence.
    assert {:ok, decision} = Router.route(@pool, virtual_key_id: ctx.key.id)
    refute Enum.any?(decision.candidates, &(&1.backend == plus.id and &1.model == "special"))
    Capability.put(plus.id, "special", [:completion, :vision], :declared, :standard)
    assert {:ok, decision} = Router.route(@pool, virtual_key_id: ctx.key.id)
    assert Enum.any?(decision.candidates, &(&1.backend == plus.id and &1.model == "special"))

    assert Enum.any?(
             decision.candidates,
             &(&1.backend == "intersection-pro" and &1.model == "special")
           )
  end

  test "a new model on an automatic personal pool remains private", ctx do
    pool = %{
      "type" => "openai:subscription",
      "scope" => "user",
      "scope_id" => Ecto.UUID.generate(),
      "model_selection" => "all"
    }

    intent = %{hd(ctx.config[:intents]) | subscription_pool: pool}
    install(Keyword.put(ctx.config, :intents, [intent]))
    {:ok, pro} = Registry.backend("intersection-pro")

    Registry.put_backend(%{
      pro
      | models: pro.models ++ ["new-private-model"],
        served_models: MapSet.put(pro.served_models, "new-private-model")
    })

    target = %{backend: pro.id, model: "new-private-model"}
    assert Registry.pool_target_policy(target) != nil
    assert {:error, :profile_forbidden} = ProfileAccess.authorize_target(target, ctx.key)
  end
end
