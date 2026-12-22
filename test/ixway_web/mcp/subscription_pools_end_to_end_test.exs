defmodule IxwayWeb.MCP.SubscriptionPoolsEndToEndTest do
  use IxwayWeb.ConnCase, async: false
  import Ixway.AccountsFixtures
  import Ixway.RoutingChangesFixtures
  alias Ixway.{Access, Repo}
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.{Operations, Plans}

  alias Ixway.Admin.Operations.{
    ProviderAdd,
    ProviderUpdate,
    RoutingProfilePut,
    SubscriptionOwnerPut
  }

  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Keys, ProfileAccess, Registry, Subscription}
  alias Ixway.MCP.Tokens
  alias Ixway.Operator.{Connections, GatewayChanges, Secrets, SecretsCache, SubscriptionPools}
  alias IxwayWeb.MCPWire

  setup do
    restore = install_topology!()
    on_exit(fn -> restore_topology(restore) end)

    assert {:ok, _} =
             Secrets.put(%{
               name: "mcp-pool-fixture",
               purpose: "provider",
               value: "synthetic-pool-fixture-credential"
             })

    on_exit(fn -> SecretsCache.delete("mcp-pool-fixture") end)
    owner = user_fixture(%{role: "owner"})
    %{owner: owner, scope: Scope.for_user(owner), token: token(owner)}
  end

  defp token(user, opts \\ %{}) do
    {:ok, _, token} =
      Tokens.create(
        Scope.for_user(user),
        Map.merge(
          %{
            name: "subscription setup",
            scopes: ["admin:read", "admin:plan"],
            all_projects: true
          },
          opts
        )
      )

    token
  end

  defp call(token, name, args \\ %{}, era \\ :modern) do
    version = if era == :modern, do: "2026-07-28", else: "2025-11-25"

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("mcp-protocol-version", version)

    params = %{"name" => name, "arguments" => args}

    {conn, params} =
      if era == :modern do
        {conn |> put_req_header("mcp-method", "tools/call") |> put_req_header("mcp-name", name),
         Map.put(params, "_meta", %{
           "io.modelcontextprotocol/protocolVersion" => version,
           "io.modelcontextprotocol/clientInfo" => %{"name" => "pool-fixture", "version" => "1"},
           "io.modelcontextprotocol/clientCapabilities" => %{}
         })}
      else
        {conn, params}
      end

    response =
      MCPWire.post(conn, %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => params
      })

    assert response.status == 200
    MCPWire.decode!(response)
  end

  defp result(reply) do
    assert %{"result" => %{"isError" => false, "structuredContent" => data}} = reply
    data
  end

  defp plan(token, operations, era \\ :modern),
    do:
      token
      |> call("plan_changes", %{"title" => "Subscription setup", "operations" => operations}, era)
      |> result()

  defp op(kind, args), do: %{"kind" => kind, "args" => args}

  defp policy,
    do: %{
      "quota" => "optional",
      "adapter" => "push",
      "subscription_type" => "subscription",
      "owner_id" => "shared-allowance",
      "plan" => "pro",
      "marginal_usd_per_request" => 0.25,
      "scarcity_usd_per_request" => 1.5
    }

  defp provider(id),
    do: %{
      "id" => id,
      "provider" => "openai",
      "dialect" => "openai_chat",
      "base_url" => "http://127.0.0.1:1",
      "secret" => "mcp-pool-fixture",
      "models" => ["pool-model"],
      "class" => "standard",
      "subscription" => policy()
    }

  defp pool(name, backend, owner),
    do: %{
      "name" => name,
      "targets" => [backend <> "/pool-model"],
      "strategy" => "pool",
      "strategy_options" => %{"objective" => "remaining_quota", "window" => "limiting"},
      "mode" => "enforce",
      "subscription_pool" => %{
        "type" => "openai:subscription",
        "scope" => "user",
        "model_selection" => "selected",
        "scope_id" => owner
      }
    }

  defp install_subscription(scope) do
    {:ok, params} = ProviderAdd.cast(provider("mcp-sub"))
    {:ok, %{fence: fence}} = ProviderAdd.describe(scope, params)
    assert {:ok, _} = ProviderAdd.apply(scope, params, fence)
  end

  test "MCP refuses partial model memberships and reports the current common models", ctx do
    for attributes <- [
          Map.put(provider("mcp-sub"), "models", ["pool-model", "special"]),
          provider("mcp-plus")
        ] do
      {:ok, params} = ProviderAdd.cast(attributes)
      {:ok, %{fence: fence}} = ProviderAdd.describe(ctx.scope, params)
      assert {:ok, _} = ProviderAdd.apply(ctx.scope, params, fence)
    end

    before = Connections.stored_document()
    profile = pool("ixway/mcp-intersection", "mcp-sub", ctx.owner.id)
    targets = ["mcp-sub/pool-model", "mcp-plus/pool-model"]

    assert %{"result" => %{"isError" => true}} =
             call(ctx.token, "plan_changes", %{
               "title" => "Refuse a member-only model",
               "operations" => [
                 op("routing.profile.put", %{
                   profile
                   | "targets" => targets ++ ["mcp-sub/special"]
                 })
               ]
             })

    assert Connections.stored_document() == before

    complete = plan(ctx.token, [op("routing.profile.put", %{profile | "targets" => targets})])
    assert {:ok, _, []} = Plans.approve(ctx.scope, complete["plan_id"], complete["digest"])
    inventory = ctx.token |> call("list_subscription_pools") |> result()

    assert [%{"available_models" => ["pool-model"], "available_model_count" => 1}] =
             inventory["items"]
  end

  test "new MCP subscriptions and pools follow all discovered models by default", ctx do
    install_subscription(ctx.scope)
    attributes = pool("ixway/mcp-auto", "mcp-sub", ctx.owner.id)
    attributes = update_in(attributes, ["subscription_pool"], &Map.delete(&1, "model_selection"))
    proposed = plan(ctx.token, [op("routing.profile.put", attributes)])
    assert {:ok, _, []} = Plans.approve(ctx.scope, proposed["plan_id"], proposed["digest"])
    saved = Connections.stored_document()["intents"]
    saved = Enum.find(saved, &(&1["name"] == "ixway/mcp-auto"))
    assert saved["subscription_pool"]["model_selection"] == "all"
    assert {:ok, backend} = Registry.backend("mcp-sub")
    assert backend.subscription["model_selection"] == "all"
    assert backend.subscription["marginal_usd_per_request"] == 0.25
    assert backend.subscription["scarcity_usd_per_request"] == 1.5

    assert :ok =
             Connections.refresh_subscription_models(
               backend,
               ["pool-model", "new-model"],
               Subscription.identity(backend)
             )

    assert Enum.find(Connections.stored_document()["intents"], &(&1["name"] == saved["name"])) ==
             saved

    inventory = ctx.token |> call("list_subscription_pools") |> result()

    assert [%{"available_models" => ["new-model", "pool-model"], "available_model_count" => 2}] =
             inventory["items"]
  end

  for era <- [:modern, :legacy] do
    @tag era: era
    test "#{era}: discover, create, review, update and delete a pool through MCP", %{
      owner: owner,
      scope: scope,
      token: token,
      era: era
    } do
      operations = token |> call("list_operations", %{}, era) |> result()
      kinds = Enum.map(operations["operations"], & &1["kind"])
      assert "subscription.owner.put" in kinds
      assert "subscription.pool.delete" in kinds

      choices =
        token
        |> call("list_subscription_pools", %{"view" => "people", "limit" => 1}, era)
        |> result()

      assert choices["total"] >= 1
      assert Enum.all?(choices["items"], &Map.has_key?(&1, "id"))

      create =
        plan(
          token,
          [
            op("provider.add", provider("mcp-sub")),
            op("subscription.owner.put", %{
              "backend" => "mcp-sub",
              "owner" => %{"user_id" => owner.id, "reserve_percent" => 25, "window" => "weekly"}
            }),
            op("routing.profile.put", pool("ixway/mcp-personal", "mcp-sub", owner.id))
          ],
          era
        )

      assert length(create["operations"]) == 3
      assert List.last(create["operations"])["after"]["untrusted_text"] =~ owner.id
      assert List.last(create["operations"])["after"]["untrusted_text"] =~ owner.email
      assert Enum.at(create["operations"], 1)["after"]["untrusted_text"] =~ owner.email

      # Consequences are Ixway's own words, so they are plain strings.
      assert List.last(create["operations"])["consequences"] |> Enum.join(" ") =~ "personal keys"

      refute Enum.any?(Connections.stored_document()["backends"], &(&1["id"] == "mcp-sub"))

      assert (token
              |> call("apply_plan", %{"plan_id" => create["plan_id"]}, era)
              |> result())["applied"] == false

      assert {:ok, _, []} = Plans.approve(scope, create["plan_id"], create["digest"])

      saved = Connections.stored_document()
      assert get_in(saved, ["subscription_owners", "mcp-sub", "user_id"]) == owner.id

      assert Enum.find(saved["backends"], &(&1["id"] == "mcp-sub"))["subscription"]["owner_id"] ==
               "shared-allowance"

      profiles =
        token |> call("list_routing_profiles", %{"name" => "ixway/mcp-personal"}, era) |> result()

      assert hd(profiles["profiles"])["subscription_pool"]["scope_id"] == owner.id

      inventory =
        token |> call("list_subscription_pools", %{"view" => "connections"}, era) |> result()

      assert [account] = inventory["items"]
      assert account["type"] == "openai:subscription"
      assert account["owner"]["reserve_percent"] == 25
      assert account["remaining_percent"] == nil
      refute Map.has_key?(account, "auth")
      refute Map.has_key?(account["subscription"], "quota_path")
      refute Jason.encode!(inventory) =~ "mcp-pool-fixture"
      refute Jason.encode!(inventory) =~ "synthetic-pool-fixture-credential"

      {:ok, mine, _} =
        Keys.create_key(scope, %{name: "my pool key", project_id: Project.default_id()})

      other = user_fixture(%{role: "owner"})

      {:ok, theirs, _} =
        Keys.create_key(Scope.for_user(other), %{
          name: "other pool key",
          project_id: Project.default_id()
        })

      {:ok, intent} = Registry.intent("ixway/mcp-personal")
      assert :ok = ProfileAccess.authorize(mine, %{intent: intent})

      assert {:error, :profile_forbidden} =
               ProfileAccess.authorize(theirs, %{
                 intent: intent
               })

      update =
        plan(
          token,
          [
            op("provider.update", %{
              "id" => "mcp-sub",
              "subscription" => Map.put(policy(), "paused", true)
            })
          ],
          era
        )

      assert {:ok, _, []} = Plans.approve(scope, update["plan_id"], update["digest"])

      assert Enum.find(Connections.stored_document()["backends"], &(&1["id"] == "mcp-sub"))[
               "subscription"
             ]["paused"]

      delete =
        plan(token, [op("subscription.pool.delete", %{"name" => "ixway/mcp-personal"})], era)

      assert {:ok, _, []} = Plans.approve(scope, delete["plan_id"], delete["digest"])
      assert Enum.any?(Connections.stored_document()["backends"], &(&1["id"] == "mcp-sub"))

      assert get_in(Connections.stored_document(), [
               "subscription_owners",
               "mcp-sub",
               "reserve_percent"
             ]) == 25

      assert (token |> call("list_subscription_pools", %{}, era) |> result())["items"] == []
    end
  end

  test "owner drift and revoked configuration authority refuse approval", %{
    scope: scope,
    token: token,
    owner: owner
  } do
    install_subscription(scope)

    owner_args = %{
      "backend" => "mcp-sub",
      "owner" => %{"user_id" => owner.id, "reserve_percent" => 25, "window" => "weekly"}
    }

    proposed = plan(token, [op("subscription.owner.put", owner_args)])
    revision = SubscriptionPools.owner_revision(Connections.stored_document(), "mcp-sub")

    assert {:ok, _} =
             SubscriptionPools.put_owner(
               scope,
               "mcp-sub",
               %{owner_args["owner"] | "reserve_percent" => 30},
               revision
             )

    assert {:error, :stale} = Plans.approve(scope, proposed["plan_id"], proposed["digest"])

    assert get_in(Connections.stored_document(), [
             "subscription_owners",
             "mcp-sub",
             "reserve_percent"
           ]) == 30

    next = plan(token, [op("subscription.owner.put", owner_args)])
    Repo.update!(Ecto.Changeset.change(owner, role: "member"))
    refute match?({:ok, _, _}, Plans.approve(scope, next["plan_id"], next["digest"]))

    assert get_in(Connections.stored_document(), [
             "subscription_owners",
             "mcp-sub",
             "reserve_percent"
           ]) == 30

    assert %{"result" => %{"isError" => true}} = call(token, "list_subscription_pools")
  end

  test "closed schemas, mixed types, missing owners and project narrowing fail closed", %{
    scope: scope,
    token: token,
    owner: owner
  } do
    assert {:error, _} =
             ProviderAdd.cast(
               put_in(provider("bad"), ["subscription", "credential"], "never-a-secret")
             )

    assert {:error, _} =
             ProviderUpdate.cast(%{
               "id" => "bad",
               "subscription" => %{
                 "adapter" => "json",
                 "quota_path" => "https://other.example/quota"
               }
             })

    assert {:error, _} =
             SubscriptionOwnerPut.cast(%{
               "backend" => "bad",
               "owner" => %{"user_id" => owner.id, "reserve_percent" => 101, "window" => "weekly"}
             })

    assert {:ok, org} =
             RoutingProfilePut.cast(%{
               "name" => "ixway/org",
               "subscription_pool" => %{
                 "type" => "openai:subscription",
                 "scope" => "organization"
               }
             })

    assert org["subscription_pool"]["scope_id"] == nil

    assert {:ok, normalized} =
             RoutingProfilePut.cast(pool("ixway/case", "mcp-sub", String.upcase(owner.id)))

    assert normalized["subscription_pool"]["scope_id"] == owner.id

    for args <- [
          %{"view" => "secrets"},
          %{"limit" => 51},
          %{"view" => "people", "unexpected" => true}
        ] do
      assert %{"result" => %{"isError" => true}} = call(token, "list_subscription_pools", args)
    end

    install_subscription(scope)

    for args <- [
          put_in(
            pool("ixway/mixed", "mcp-sub", owner.id),
            ["subscription_pool", "type"],
            "zai:coding_plan"
          ),
          put_in(
            pool("ixway/missing", "mcp-sub", owner.id),
            ["subscription_pool", "scope_id"],
            Ecto.UUID.generate()
          )
        ] do
      assert %{"result" => %{"isError" => true}} =
               call(token, "plan_changes", %{
                 "title" => "refuse",
                 "operations" => [op("routing.profile.put", args)]
               })
    end

    narrow = token(owner, %{all_projects: false, project_ids: [Project.default_id()]})

    kinds =
      narrow
      |> call("list_operations")
      |> result()
      |> Map.fetch!("operations")
      |> Enum.map(& &1["kind"])

    refute "subscription.owner.put" in kinds
    refute "subscription.pool.delete" in kinds

    assert %{"result" => %{"isError" => true}} =
             call(narrow, "plan_changes", %{
               "title" => "refuse",
               "operations" => [
                 op("routing.profile.put", pool("ixway/denied", "mcp-sub", owner.id))
               ]
             })

    assert Operations.project_bound?("subscription.owner.put") == false
    assert GatewayChanges.permitted?(Access.scope(%{id: owner.id}))
  end
end
