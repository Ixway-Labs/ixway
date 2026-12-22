defmodule IxwayWeb.Plugs.GatewayPhysicalResourceTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  import Plug.Conn
  import Plug.Test
  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Gateway.Qualification.Authority
  alias Ixway.LocalInference.Control
  alias Ixway.Observe
  alias IxwayWeb.Plugs.Gateway

  setup do
    Ixway.GlobalState.isolate()
    owner = self()

    plug = fn conn, _opts ->
      send(owner, {:physical_hit, self(), conn.request_path})

      receive do
        :release -> :ok
      after
        10_000 -> raise "fixture upstream was not released"
      end

      body =
        Jason.encode!(%{
          choices: [%{message: %{role: "assistant", content: "Four."}, finish_reason: "stop"}],
          usage: %{prompt_tokens: 12, completion_tokens: 2, total_tokens: 14}
        })

      conn |> put_resp_content_type("application/json") |> send_resp(200, body)
    end

    server = start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    original = Application.get_env(:ixway, Ixway.Gateway)
    group = "physical-fixture-#{System.unique_integer([:positive])}"

    backends =
      for id <- ["physical-a", "physical-b"],
          do: %{
            id: id,
            engine: :ollama,
            location: :local,
            dialect: :openai_chat,
            base_url: "http://127.0.0.1:#{port}",
            models: ["tiny"],
            auth: :none,
            priority: 1,
            resource_group: group,
            resource_authority: :qualified_v1
          }

    Application.put_env(:ixway, Ixway.Gateway,
      backends: backends,
      aliases:
        Enum.map(backends, fn backend ->
          %{
            name: backend.id <> "/tiny",
            targets: [%{backend: backend.id, model: "tiny"}],
            residency: :local_only
          }
        end),
      intents: [],
      baseline: nil,
      raw_capture: true
    )

    Registry.reload()
    scope = Scope.for_user(user_fixture(%{role: "owner"}))

    assert {:ok, resource} =
             Control.reserve_resource(scope, %{
               "resource_key" => "resource:" <> group,
               "direct_work" => "exclusive",
               "capacity" => 1,
               "gateway_fence_ref" => "fixture:only-test-gateway",
               "engine_fence_ref" => "fixture:owned-stub-terminal",
               "proof_ref" => "fixture:exclusive-engine",
               "cancellation" => "retain_uncertain",
               "max_request_bytes" => 2048,
               "max_output_tokens" => 32,
               "context_tokens" => 4096,
               "template_reserve_tokens" => 512,
               "dialects" => ["openai_chat"]
             })

    assert :ok = Authority.refresh_sync()
    {:ok, _, token_a} = Keys.create_key(%{name: "physical-key-a"})
    {:ok, _, token_b} = Keys.create_key(%{name: "physical-key-b"})

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      Authority.refresh_sync()
    end)

    %{token_a: token_a, token_b: token_b, resource: resource, scope: scope}
  end

  test "ordinary keys and sibling endpoints cannot race past the same physical slot", ctx do
    first = Task.async(fn -> request(ctx.token_a, "physical-a/tiny") end)
    assert_receive {:physical_hit, upstream, "/v1/chat/completions"}
    second = request(ctx.token_b, "physical-b/tiny")
    assert second.status == 429
    assert Jason.decode!(second.resp_body)["error"]["reason"] == "physical_resource_busy"
    refute_receive {:physical_hit, _, _}, 50
    send(upstream, :release)
    assert Task.await(first).status == 200
    assert summary(ctx) == []
    third = Task.async(fn -> request(ctx.token_b, "physical-b/tiny") end)
    assert_receive {:physical_hit, next, _}
    send(next, :release)
    assert Task.await(third).status == 200
  end

  test "closing or shrinking admission retains in-flight custody and refuses the next endpoint",
       ctx do
    first = Task.async(fn -> request(ctx.token_a, "physical-a/tiny") end)
    assert_receive {:physical_hit, upstream, _}

    assert {:ok, _} =
             Control.close_resource(
               ctx.scope,
               ctx.resource.key,
               ctx.resource.generation,
               "fixture cap reduction to zero"
             )

    second = request(ctx.token_b, "physical-b/tiny")
    assert second.status == 503
    refute_receive {:physical_hit, _, _}, 50
    assert [%{state: :active}] = summary(ctx)
    send(upstream, :release)
    assert Task.await(first).status == 200
    assert summary(ctx) == []
    assert request(ctx.token_b, "physical-b/tiny").status == 503
  end

  test "an unbounded or parallel request never reaches the engine", ctx do
    for controls <- [
          %{"max_tokens" => nil},
          %{"max_tokens" => 33},
          %{"max_tokens" => nil, "max_output_tokens" => 32},
          %{"max_tokens" => nil, "max_completion_tokens" => 32},
          %{"n" => 2},
          %{"previous_response_id" => "external-state"}
        ] do
      assert request(ctx.token_a, "physical-a/tiny", controls).status == 503
      refute_receive {:physical_hit, _, _}, 20
    end
  end

  test "caller death cannot free continuing engine work or admit repeated probes", ctx do
    first = Task.async(fn -> request(ctx.token_a, "physical-a/tiny") end)
    assert_receive {:physical_hit, upstream, _}
    Task.shutdown(first, :brutal_kill)

    Ixway.TestSync.await(
      Authority,
      fn ->
        Enum.any?(summary(ctx), &(&1.state == :uncertain))
      end,
      2_000
    )

    for _ <- 1..3 do
      assert request(ctx.token_b, "physical-b/tiny").status == 503
      refute_receive {:physical_hit, _, _}, 20
    end

    assert Process.alive?(upstream)
    send(upstream, :release)
    assert [%{state: :uncertain}] = summary(ctx)
  end

  defp summary(ctx),
    do: Enum.filter(Authority.work_summary(), &(&1.resource_key == ctx.resource.key))

  defp request(token, model, controls \\ %{}) do
    body =
      Map.merge(
        %{
          "model" => model,
          "max_tokens" => 32,
          "stream" => false,
          "messages" => [%{"role" => "user", "content" => "Return four."}]
        },
        controls
      )

    conn(:post, "/v1/chat/completions", Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
    |> Gateway.call([])
  end
end
