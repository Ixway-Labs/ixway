defmodule Ixway.Subscriptions.ModelWorkerTest do
  use Ixway.DataCase, async: false
  import Ixway.RoutingChangesFixtures
  alias Ixway.Gateway.{Backend, Capability, Registry, Subscription}
  alias Ixway.Operator.{Connections, Secrets, SecretsCache, Settings}
  alias Ixway.Subscriptions.ModelWorker

  setup do
    restore = install_topology!()
    on_exit(fn -> restore_topology(restore) end)
    models = start_supervised!({Agent, fn -> ["first-model"] end})
    owner = self()

    plug = fn conn, _opts ->
      send(owner, {:model_list_request, conn.method, conn.request_path, conn.req_headers})
      respond(conn, Agent.get(models, & &1), owner)
    end

    server = start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "follow-subscription",
                 "provider" => "openai",
                 "dialect" => "openai_chat",
                 "base_url" => "http://127.0.0.1:#{port}",
                 "models" => "",
                 "auth" => "new_secret",
                 "auth_scheme" => "bearer",
                 "credential" => "synthetic-model-list",
                 "subscription_quota" => "optional",
                 "subscription_model_selection" => "all"
               },
               nil
             )

    %{auth: {:bearer, {:secret, name}}} = backend()
    on_exit(fn -> SecretsCache.delete(name) end)

    %{models: models}
  end

  defp refresh, do: ModelWorker.perform(%Oban.Job{args: %{"backend" => "follow-subscription"}})
  defp backend, do: elem(Registry.backend("follow-subscription"), 1)

  defp respond(conn, :error, _owner), do: Plug.Conn.send_resp(conn, 503, "")

  defp respond(conn, :partial, _owner),
    do:
      Plug.Conn.send_resp(
        conn,
        200,
        Jason.encode!(%{data: [%{id: "partial-model"}], has_more: true})
      )

  defp respond(conn, {:blocked, models}, owner) do
    send(owner, {:model_list_blocked, self()})

    receive do
      :release -> respond(conn, models, owner)
    after
      10_000 -> Plug.Conn.send_resp(conn, 504, "")
    end
  end

  defp respond(conn, ids, _owner),
    do:
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(%{data: Enum.map(ids, &%{id: &1})}))

  test "new automatic connections start empty, enable discoveries and follow rolling additions and removals",
       ctx do
    assert Backend.served_models(backend()) == []
    assert :ok = refresh()
    assert Backend.served_models(backend()) == ["first-model"]
    assert_receive {:model_list_request, "GET", "/v1/models", headers}
    assert {"authorization", "Bearer synthetic-model-list"} in headers
    assert Capability.describe("follow-subscription", "first-model").class == nil

    Agent.update(ctx.models, fn _ -> ["first-model", "new-model"] end)
    assert :ok = refresh()
    assert Backend.served_models(backend()) == ["first-model", "new-model"]
    Agent.update(ctx.models, fn _ -> ["new-model"] end)
    assert :ok = refresh()
    assert Backend.served_models(backend()) == ["new-model"]

    Agent.update(ctx.models, fn _ -> [] end)
    assert :ok = refresh()
    assert Backend.served_models(backend()) == []
    refute_receive {:model_list_request, "POST", _, _}, 20
  end

  test "failed and incomplete observations preserve the current models", ctx do
    assert :ok = refresh()

    for response <- [:error, :partial] do
      Agent.update(ctx.models, fn _ -> response end)
      assert :ok = refresh()
      assert Backend.served_models(backend()) == ["first-model"]
    end
  end

  test "switching to selected models fences an outstanding discovery and stops polling" do
    assert :ok = refresh()
    old = backend()
    identity = Subscription.identity(old)
    document = Connections.stored_document()

    document =
      Map.update!(document, "backends", fn rows ->
        Enum.map(rows, fn row ->
          if row["id"] == old.id,
            do: put_in(row, ["subscription", "model_selection"], "selected"),
            else: row
        end)
      end)

    assert {:ok, _} = Settings.put("gateway.topology", document)

    assert {:error, :stale_connection} =
             Connections.refresh_subscription_models(old, ["unreviewed-model"], identity)

    assert :ok = refresh()
    assert Backend.served_models(backend()) == ["first-model"]
  end

  test "a changed credential cannot receive a model list fetched with the old credential" do
    assert :ok = refresh()
    old = backend()
    identity = Subscription.identity(old)
    document = Connections.stored_document()

    assert {:ok, _} =
             Secrets.put(%{
               name: "follow-rotated",
               purpose: "provider",
               value: "rotated-synthetic"
             })

    on_exit(fn -> SecretsCache.delete("follow-rotated") end)

    document =
      Map.update!(document, "backends", fn rows ->
        Enum.map(rows, fn row ->
          if row["id"] == old.id, do: put_in(row, ["auth", "secret"], "follow-rotated"), else: row
        end)
      end)

    assert {:ok, _} = Settings.put("gateway.topology", document)

    assert {:error, :stale_connection} =
             Connections.refresh_subscription_models(old, ["wrong-account-model"], identity)

    assert Backend.served_models(backend()) == ["first-model"]
  end

  test "replacing the value under the same secret name fences an in-flight model response", ctx do
    assert :ok = refresh()
    %{auth: {:bearer, {:secret, name}}} = backend()
    Agent.update(ctx.models, fn _ -> {:blocked, ["old-account-model"]} end)
    task = Task.async(&refresh/0)
    assert_receive {:model_list_blocked, server}, 5_000

    assert {:ok, _} =
             Secrets.put(%{name: name, purpose: "provider", value: "rotated-synthetic-value"})

    send(server, :release)
    assert :ok = Task.await(task, 5_000)
    assert Backend.served_models(backend()) == ["first-model"]
  end
end
