defmodule Ixway.Subscriptions.PollerTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  import Plug.Conn
  alias Ixway.Accounts.{Scope, UserToken}
  alias Ixway.Gateway.{Registry, Subscription}
  alias Ixway.Subscriptions.Poller

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    id = Ecto.UUID.generate()

    backend = %{
      id: id,
      provider: :openai,
      base_url: "https://api.z.ai/api/coding/paas/v4",
      auth: {:bearer, "synthetic-zai-token"},
      models: ["glm-test"],
      subscription: %{"adapter" => "zai"}
    }

    Application.put_env(:ixway, Ixway.Gateway, backends: [backend], aliases: [], intents: [])
    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, parsed} = Registry.backend(id)
    %{backend: parsed}
  end

  test "ZAI quota query uses only its origin and current credential and persists normalized data",
       %{backend: backend} do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.host == "api.z.ai"
      assert conn.request_path == "/api/monitor/usage/quota/limit"
      assert get_req_header(conn, "authorization") == ["synthetic-zai-token"]

      Req.Test.json(conn, %{
        "success" => true,
        "data" => %{
          "limits" => [
            %{"type" => "TOKENS_LIMIT", "percentage" => 23}
          ]
        }
      })
    end)

    assert {:ok, quota} = Poller.poll(backend, plug: {Req.Test, __MODULE__})
    assert [%{"used_percent" => 23, "reset_at" => nil}] = quota["windows"]
    assert Subscription.fact(backend)["remaining_percent"] == 77
    refute inspect(quota) =~ "synthetic-zai-token"
  end

  test "redirects, oversized replies and malformed provider data never become quota", %{
    backend: backend
  } do
    Req.Test.stub(__MODULE__, fn conn ->
      put_resp_header(conn, "location", "https://elsewhere.invalid") |> send_resp(302, "")
    end)

    assert {:error, _} = Poller.poll(backend, plug: {Req.Test, __MODULE__})
    Req.Test.stub(__MODULE__, fn conn -> send_resp(conn, 200, String.duplicate("x", 65_537)) end)
    assert {:error, _} = Poller.poll(backend, plug: {Req.Test, __MODULE__})

    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"credential" => "must-not-persist"})
    end)

    assert {:error, _} = Poller.poll(backend, plug: {Req.Test, __MODULE__})
    assert {:error, _} = Subscription.authorize(backend, :interactive)
  end

  test "a connection changed while polling discards the late observation", %{backend: backend} do
    Req.Test.stub(__MODULE__, fn conn ->
      config = Application.fetch_env!(:ixway, Ixway.Gateway)
      [current] = config[:backends]

      Application.put_env(
        :ixway,
        Ixway.Gateway,
        Keyword.put(config, :backends, [%{current | auth: {:bearer, "replacement"}}])
      )

      Registry.reload()

      Req.Test.json(conn, %{
        "data" => %{"limits" => [%{"type" => "TOKENS_LIMIT", "percentage" => 0}]}
      })
    end)

    assert {:error, _} = Poller.poll(backend, plug: {Req.Test, __MODULE__})
    assert Ixway.Subscriptions.list() |> hd() |> Map.fetch!("remaining_percent") == nil
  end

  test "an explicit refresh rechecks revoked, logged-out and uncommitted callers before HTTP", %{
    backend: backend
  } do
    Req.Test.stub(__MODULE__, fn _ -> flunk("refused quota refresh made an HTTP request") end)
    user = user_fixture(%{role: "owner"})
    caller = Scope.for_user(user)

    assert {:ok, :refused} =
             Repo.transact(fn ->
               assert {:error, :authority_revoked} =
                        Poller.poll_checked(caller, backend, plug: {Req.Test, __MODULE__})

               {:ok, :refused}
             end)

    Repo.delete!(Repo.get!(UserToken, user.auth_session_id))

    assert {:error, :authority_revoked} =
             Poller.poll_checked(caller, backend, plug: {Req.Test, __MODULE__})

    user = user_fixture(%{role: "owner"})
    caller = Scope.for_user(user)
    Repo.update!(Ecto.Changeset.change(user, status: "suspended"))

    assert {:error, :authority_revoked} =
             Poller.poll_checked(caller, backend, plug: {Req.Test, __MODULE__})
  end

  test "revocation while HTTP is in flight discards its resulting quota", %{backend: backend} do
    user = user_fixture(%{role: "owner"})
    caller = Scope.for_user(user)

    Req.Test.stub(__MODULE__, fn conn ->
      Repo.update!(Ecto.Changeset.change(user, status: "suspended"))

      Req.Test.json(conn, %{
        "data" => %{"limits" => [%{"type" => "TOKENS_LIMIT", "percentage" => 0}]}
      })
    end)

    assert {:error, :forbidden} =
             Poller.poll_checked(caller, backend, plug: {Req.Test, __MODULE__})

    assert Ixway.Subscriptions.list() |> hd() |> Map.fetch!("remaining_percent") == nil
  end
end
