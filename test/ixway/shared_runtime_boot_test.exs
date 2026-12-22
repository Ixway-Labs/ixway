defmodule Ixway.SharedRuntimeBootTest do
  use ExUnit.Case, async: false

  test "an explicit shared deployment is refused before starting any isolated children" do
    previous = Application.fetch_env(:ixway, Ixway.SharedRuntime)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ixway, Ixway.SharedRuntime, value)
        :error -> Application.delete_env(:ixway, Ixway.SharedRuntime)
      end
    end)

    Application.put_env(:ixway, Ixway.SharedRuntime, :shared)
    assert {:error, :shared_runtime_unavailable} = Ixway.Application.start(:normal, [])

    Application.put_env(:ixway, Ixway.SharedRuntime, "shared")
    assert {:error, :invalid_runtime_topology} = Ixway.Application.start(:normal, [])

    assert is_pid(Process.whereis(Ixway.Installation.Guard))
    assert is_pid(Process.whereis(IxwayWeb.Endpoint))
  end
end
