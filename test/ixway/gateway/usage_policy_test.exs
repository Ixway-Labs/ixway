defmodule Ixway.Gateway.UsagePolicyTest do
  use ExUnit.Case, async: false
  alias Ixway.Gateway.{Key, UsagePolicy}

  defmodule Provider do
    @behaviour UsagePolicy
    def reserve(request) do
      send(self(), {:reserve, request})

      if request.output_cap,
        do: {:ok, %{"id" => request.request_id}},
        else: {:error, :request_limit_required}
    end

    def release(permit) do
      send(self(), {:release, permit})
      :ok
    end

    def status, do: %{"mode" => "example"}
    def management(_, _), do: {:error, :disabled}
  end

  defmodule Broken do
    def reserve(_), do: exit(:unavailable)
  end

  defmodule Custody do
    @behaviour UsagePolicy
    defdelegate reserve(request), to: Provider
    defdelegate release(permit), to: Provider
    defdelegate management(action, data), to: Provider

    def commit_dispatch(request, permit) do
      send(self(), {:custody, request.request_id, permit})

      case Process.get(:custody_result, :ok) do
        :raise -> raise "unavailable"
        :exit -> exit(:unavailable)
        result -> result
      end
    end
  end

  setup do
    prior = Application.get_env(:ixway, UsagePolicy)

    on_exit(fn ->
      if prior,
        do: Application.put_env(:ixway, UsagePolicy, prior),
        else: Application.delete_env(:ixway, UsagePolicy)
    end)

    :ok
  end

  test "standalone path passes through without an installed provider" do
    Application.delete_env(:ixway, UsagePolicy)
    assert {:ok, :passed} = UsagePolicy.run(%{}, fn %{} -> :passed end)
    assert :ok = UsagePolicy.drain(100)
    Application.put_env(:ixway, UsagePolicy, provider: Provider)
    assert {:error, :usage_policy_drain_unsupported} = UsagePolicy.drain(100)
  end

  test "authenticated ownership is supplied and release runs after a failure" do
    Application.put_env(:ixway, UsagePolicy, provider: Provider)
    assert UsagePolicy.status() == %{"mode" => "example"}
    context = context()

    assert_raise RuntimeError, "downstream", fn ->
      UsagePolicy.run(context, fn admitted ->
        assert admitted.usage_permit == %{"id" => context.request_id}
        raise "downstream"
      end)
    end

    assert_receive {:reserve, %{user_id: "owner", internal: false}}
    assert_receive {:release, %{"id" => _}}
  end

  test "refusal or provider failure cannot dispatch inference" do
    Application.put_env(:ixway, UsagePolicy, provider: Provider)

    assert {:error, :request_limit_required} =
             UsagePolicy.run(%{context() | output_cap: nil}, fn _ -> flunk("dispatched") end)

    Application.put_env(:ixway, UsagePolicy, provider: Broken)

    assert {:error, :usage_policy_unavailable} =
             UsagePolicy.run(context(), fn _ -> flunk("dispatched") end)
  end

  test "an optional custody commit must finish before downstream execution" do
    Application.put_env(:ixway, UsagePolicy, provider: Custody)
    context = context()
    request_id = context.request_id

    assert {:ok, :passed} =
             UsagePolicy.run(context, fn admitted ->
               assert_receive {:reserve, %{request_id: ^request_id}}
               assert_receive {:custody, ^request_id, permit}
               assert admitted.usage_permit == permit
               :passed
             end)

    assert_receive {:release, _}
  end

  test "failed or uncertain custody never executes downstream or fabricates settlement" do
    Application.put_env(:ixway, UsagePolicy, provider: Custody)

    for result <- [:raise, :exit, {:error, :unavailable}, :unexpected] do
      Process.put(:custody_result, result)

      assert {:error, :usage_policy_unavailable} =
               UsagePolicy.run(context(), fn _ -> flunk("dispatched without custody") end)

      assert_receive {:release, _}
    end
  end

  defp context do
    %{
      key: %Key{id: "key", owner_user_id: "owner", custody_kind: "personal"},
      request_id: Ecto.UUID.generate(),
      requested_at: DateTime.utc_now(),
      raw_body: "{}",
      output_cap: 100,
      kind: :chat
    }
  end
end
