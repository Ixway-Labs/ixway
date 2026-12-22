defmodule Ixway.Query.ServiceConcurrencyTest do
  use Ixway.DataCase, async: false

  alias Ixway.{Automation, Execution}
  alias Ixway.Query.{Executor, Scope}

  test "distinct verified platform actors have independent query slots" do
    {:ok, project} =
      Execution.create_project(%{
        slug: "query-service-#{Ecto.UUID.generate()}",
        name: "Query service"
      })

    [{first, first_token}, {second, second_token}] =
      for _ <- 1..2 do
        {:ok, identity, token} =
          Automation.provision(
            "query-slot-#{Ecto.UUID.generate()}",
            [:query_read, :aggregate_read],
            [project.id],
            DateTime.add(DateTime.utc_now(:second), 3600)
          )

        {identity, token}
      end

    first_scope = first_token |> Automation.authenticate() |> Scope.for_caller()
    second_scope = second_token |> Automation.authenticate() |> Scope.for_caller()
    assert first_scope.user == nil
    assert second_scope.user == nil
    assert Scope.key(first_scope) == {:service, first.id}
    assert Scope.key(second_scope) == {:service, second.id}
    assert Scope.key(first_scope) != Scope.key(second_scope)

    :ok = GenServer.call(Executor, {:acquire, Scope.key(first_scope)})

    try do
      assert Executor.busy?(first_scope)
      refute Executor.busy?(second_scope)
      assert :busy = GenServer.call(Executor, {:acquire, Scope.key(first_scope)})
      assert :ok = GenServer.call(Executor, {:acquire, Scope.key(second_scope)})
      assert Executor.busy?(second_scope)
    after
      GenServer.call(Executor, {:release, Scope.key(first_scope)})
      GenServer.call(Executor, {:release, Scope.key(second_scope)})
    end

    refute Executor.busy?(first_scope)
    refute Executor.busy?(second_scope)
  end

  test "service slots use the verified actor id, independently of optional user presentation" do
    actor_id = Ecto.UUID.generate()
    service = %Ixway.Accounts.Scope{actor_type: :service, actor_id: actor_id, access_version: 1}
    scope = %Scope{caller: service, user: %{id: Ecto.UUID.generate()}}

    assert Scope.key(scope) == {:service, actor_id}
    assert Scope.key(%Scope{caller: %{service | actor_id: "not-a-uuid"}}) == :anonymous
    assert Scope.key(%Scope{}) == :anonymous
    assert Scope.key(Scope.universal()) == :anonymous
  end
end
