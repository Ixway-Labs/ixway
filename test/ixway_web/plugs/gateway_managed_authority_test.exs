defmodule IxwayWeb.Plugs.GatewayManagedAuthorityTest do
  use Ixway.DataCase, async: false
  import Plug.Test
  import Plug.Conn
  import Ixway.OIDCFixtures
  alias Ixway.Bench.{Profile, StubProvider}
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.{Management, Observe}
  alias IxwayWeb.Plugs.Gateway
  alias IxwayWeb.Plugs.SystemOne

  setup do
    {f, user, binding} = external_user_fixture()
    previous = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, previous)
      Registry.reload()
    end)

    {:ok, key, token} = Keys.create_key_system(%{name: "managed-cut-#{user.id}"})
    Keys.warm_cache()
    %{f: f, binding: binding, token: token, key: key}
  end

  test "observed last-owner revocation ends an active stream and records its actual reason", f do
    fixed = fn ms -> %{min: ms, p50: ms, p90: ms, p99: ms} end

    upstream =
      StubProvider.start(
        always: "bench-stream",
        notify: self(),
        profile: Profile.new(latency: fixed.(1), chunk_latency: fixed.(20))
      )

    configure(upstream)
    session = Ecto.UUID.generate()
    task = Task.async(fn -> request(f.token, session, true) end)
    assert_receive {:stub_hit, _, _}, 2_000
    Process.sleep(100)
    revoke(f)
    conn = Task.await(task)
    assert conn.status == 200
    assert conn.resp_body =~ "permission_error"
    assert conn.resp_body =~ "authority was revoked"
    refute conn.resp_body =~ "chunk 200 "
    Observe.sync()
    row = Repo.one!(from r in Ixway.Observe.RequestRecord, where: r.session_id == ^session)
    assert row.status == "gateway_error"
    assert row.interrupted
    assert row.error["type"] == "authority_revoked"
  end

  test "revocation cuts a silent buffered request before its upstream can finish", f do
    latency = %{min: 3_000, p50: 3_000, p90: 3_000, p99: 3_000}
    upstream = StubProvider.start(notify: self(), profile: Profile.new(latency: latency))
    configure(upstream)
    task = Task.async(fn -> request(f.token, Ecto.UUID.generate(), false) end)
    assert_receive {:stub_hit, _, _}, 2_000
    revoke(f)
    conn = Task.await(task, 2_000)
    assert conn.status == 403
    assert conn.resp_body =~ "authority was revoked"
  end

  test "typed System One work is canceled and settles as a gateway revocation", f do
    alias Ixway.ManagedPolicy
    alias Ixway.Operator.Settings
    alias Ixway.Routing.Intelligence.Config
    old = Application.get_env(:ixway, ManagedPolicy, [])

    on_exit(fn ->
      Application.put_env(:ixway, ManagedPolicy, old)
    end)

    pid =
      start_supervised!(
        {Bandit,
         plug: {Ixway.SystemOneStub, owner: self(), pause: 3_000}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    Application.put_env(:ixway, ManagedPolicy,
      settings: %{
        Config.setting() => %{
          "managed" => %{
            "provider" => "endpoint",
            "base_url" => "http://127.0.0.1:#{port}",
            "model" => "fixture-1",
            "residency" => "local",
            "credential" => nil,
            "api_enabled" => true,
            "api_key_ids" => [f.key.id]
          }
        }
      }
    )

    assert :ok = Settings.configure_deployment(:managed)

    # Keep catalogue initialization outside the wait for an in-flight provider call.
    LLMDB.Catalog.ensure_loaded!()

    body =
      Jason.encode!(%{
        "model" => "fixture-1",
        "state" => "text",
        "questions" => %{"useful" => %{"type" => "noul", "prompt" => "Useful?"}}
      })

    task =
      Task.async(fn ->
        conn(:post, "/v1/systemone", body)
        |> put_req_header("x-ixway-key", f.token)
        |> put_req_header("content-type", "application/json")
        |> SystemOne.call([])
      end)

    assert_receive {:system_one_call, _, _}, 2_000
    revoke(f)
    response = Task.await(task, 2_000)
    assert response.status == 403
    assert response.resp_body =~ "authority was revoked"
    [id] = get_resp_header(response, "x-ixway-request-id")
    Observe.sync()
    row = Repo.get!(Ixway.Observe.RequestRecord, id)
    assert row.status == "gateway_error"
    assert row.error["type"] == "authority_revoked"
    assert row.interrupted
  end

  defp configure(url) do
    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "managed-stub",
          base_url: url,
          dialect: :anthropic,
          engine: :cloud,
          auth: :none,
          models: ["claude-managed"]
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false,
      stream_keepalive_ms: 20
    )

    Registry.reload()
  end

  defp request(token, session, stream) do
    body =
      Jason.encode!(%{
        "model" => "claude-managed",
        "max_tokens" => 64,
        "stream" => stream,
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    conn(:post, "/v1/messages", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> put_req_header("x-ixway-session-id", session)
    |> Gateway.call(Gateway.init([]))
  end

  defp revoke(f) do
    payload = %{
      "operation_id" => Ecto.UUID.generate(),
      "directory_id" => f.binding["directory_id"],
      "expected_revision" => 1
    }

    assert {:ok, _} =
             Management.Directory.revoke(
               directory_assertion(f.f, "directory.revoke", payload),
               payload
             )
  end
end
