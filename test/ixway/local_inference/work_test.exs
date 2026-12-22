defmodule Ixway.Gateway.Qualification.WorkTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  import Ecto.Query
  alias Ixway.Accounts.Scope
  alias Ixway.Egress.Result
  alias Ixway.Gateway.Qualification.{Authority, Work}
  alias Ixway.LocalInference.{Control, Resource}
  alias Ixway.Repo

  setup do
    Ixway.GlobalState.isolate()
    scope = Scope.for_user(user_fixture(%{role: "owner"}))
    key = "resource:qualified/fixture-#{System.unique_integer([:positive])}"

    payload = %{
      "resource_key" => key,
      "direct_work" => "exclusive",
      "capacity" => 1,
      "gateway_fence_ref" => "fixture:only-test-gateway",
      "engine_fence_ref" => "fixture:owned-stub-terminal",
      "proof_ref" => "fixture:exclusive-engine-and-gateway-fence",
      "cancellation" => "retain_uncertain",
      "max_request_bytes" => 4096,
      "max_output_tokens" => 256,
      "context_tokens" => 4096,
      "template_reserve_tokens" => 512,
      "dialects" => ["openai_chat"]
    }

    assert {:ok, resource} = Control.reserve_resource(scope, payload)
    assert :ok = Authority.refresh_sync()
    on_exit(fn -> Authority.refresh_sync() end)
    %{scope: scope, resource: resource, payload: payload}
  end

  test "all callers share one atomic physical slot and uncertainty retains it", ctx do
    assert {:ok, lease} =
             Authority.acquire_work(
               ctx.resource.key,
               ctx.resource.generation,
               Ecto.UUID.generate()
             )

    assert {:error, :physical_resource_busy} =
             Authority.acquire_work(
               ctx.resource.key,
               ctx.resource.generation,
               Ecto.UUID.generate()
             )

    assert {:ok, %{active: 1, uncertain: 0, device_work: :unknown}} =
             Authority.resource_summary(ctx.resource.key)

    assert :ok = Authority.finish_work(lease, :uncertain)

    assert {:ok, %{active: 0, uncertain: 1, remaining_work: :unknown}} =
             Authority.resource_summary(ctx.resource.key)

    assert {:error, :physical_work_uncertain} =
             Authority.acquire_work(
               ctx.resource.key,
               ctx.resource.generation,
               Ecto.UUID.generate()
             )

    assert [%{state: :uncertain}] = summary(ctx)
    assert :ok = Authority.finish_work(lease, :completed)

    assert {:ok, next} =
             Authority.acquire_work(
               ctx.resource.key,
               ctx.resource.generation,
               Ecto.UUID.generate()
             )

    assert :ok = Authority.finish_work(next, :not_dispatched)
    assert {:ok, %{active: 0, uncertain: 0}} = Authority.resource_summary(ctx.resource.key)
  end

  test "caller death retains work; an authority restart cannot restore a lease", ctx do
    parent = self()

    pid =
      spawn(fn ->
        result =
          Authority.acquire_work(ctx.resource.key, ctx.resource.generation, Ecto.UUID.generate())

        send(parent, {:acquired, result})

        receive do
          :finish -> :ok
        end
      end)

    assert_receive {:acquired, {:ok, _}}
    Process.exit(pid, :kill)
    assert_uncertain(ctx, 50)
    runtime = Authority.runtime_id()
    assert :ok = Supervisor.terminate_child(Ixway.Supervisor, Authority)
    assert {:ok, _} = Supervisor.restart_child(Ixway.Supervisor, Authority)
    assert Authority.runtime_id() == runtime
    assert :ok = Authority.refresh_sync()
    assert {:error, :physical_resource_unavailable} = Authority.resource(ctx.resource.key)

    assert {:ok, _} =
             Control.close_resource(
               ctx.scope,
               ctx.resource.key,
               ctx.resource.generation,
               "fixture recovery"
             )

    assert {:error, :gateway_restart_required} =
             Control.reserve_resource(
               ctx.scope,
               Map.merge(ctx.payload, %{"fence_confirmed" => true}),
               ctx.resource.generation
             )
  end

  test "closed generation cannot resurrect through stale primary data", ctx do
    assert {:ok, _} =
             Control.close_resource(
               ctx.scope,
               ctx.resource.key,
               ctx.resource.generation,
               "close fixture"
             )

    Repo.update_all(from(r in Resource, where: r.key == ^ctx.resource.key),
      set: [state: "leased"]
    )

    assert :ok = Authority.refresh_sync()
    assert {:error, :physical_resource_unavailable} = Authority.resource(ctx.resource.key)
  end

  test "another gateway cannot consume this runtime's preallocation", ctx do
    Repo.update_all(from(r in Resource, where: r.key == ^ctx.resource.key),
      set: [owner_node: "other@fixture"]
    )

    assert :ok = Authority.refresh_sync()

    assert {:error, :physical_resource_unavailable} =
             Authority.acquire_work(
               ctx.resource.key,
               ctx.resource.generation,
               Ecto.UUID.generate()
             )
  end

  test "only complete engine protocol terminals establish release" do
    result = %Result{http_status: 200, body: ~s({"choices":[{"finish_reason":"stop"}]})}
    assert :completed = Work.completion({:ok, nil, result}, false, :openai_chat)

    assert :uncertain =
             Work.completion({:ok, nil, %{result | client_closed: true}}, false, :openai_chat)

    assert :uncertain =
             Work.completion({:ok, nil, %{result | body: "socket closed"}}, false, :openai_chat)

    assert :uncertain = Work.completion({:error, nil, :timeout}, false, :openai_chat)

    stream = %{
      result
      | body: "data: {\"choices\":[{\"delta\":{\"content\":\"data: [DONE]\"}}]}\n\n"
    }

    assert :uncertain = Work.completion({:ok, nil, stream}, true, :openai_chat)

    assert :completed =
             Work.completion(
               {:ok, nil, %{stream | body: stream.body <> "data: [DONE]\n\n"}},
               true,
               :openai_chat
             )
  end

  test "a terminal line without SSE dispatch keeps physical custody uncertain" do
    for {dialect, frame} <- [
          {:openai_chat, "data: [DONE]"},
          {:anthropic, ~s(event: message_stop\ndata: {"type":"message_stop"})}
        ] do
      for suffix <- ["", "\n"] do
        result = %Result{http_status: 200, body: frame <> suffix}
        assert :uncertain = Work.completion({:ok, nil, result}, true, dialect)
      end

      result = %Result{http_status: 200, body: frame <> "\n\n"}
      assert :completed = Work.completion({:ok, nil, result}, true, dialect)
    end
  end

  defp summary(ctx),
    do: Enum.filter(Authority.work_summary(), &(&1.resource_key == ctx.resource.key))

  defp assert_uncertain(_ctx, 0), do: flunk("owner death did not retain uncertainty")

  defp assert_uncertain(ctx, attempts) do
    if Enum.any?(summary(ctx), &(&1.state == :uncertain)),
      do: :ok,
      else:
        (
          Process.sleep(5)
          assert_uncertain(ctx, attempts - 1)
        )
  end
end
