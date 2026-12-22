defmodule Ixway.Accounts.CommandAtomicityTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Commands}
  alias Ixway.Accounts.{Scope, User}

  test "a rolled-back checked command cannot publish speculative authorization or cache changes" do
    owner = user_fixture(%{role: "owner"})
    caller = Scope.for_user(owner)
    pid = self()

    assert :refused =
             Commands.run(
               caller,
               &Access.allowed?(&1, :access_manage),
               fn ->
                 Repo.update!(Ecto.Changeset.change(owner, content_read: false))
                 Commands.after_commit(fn -> send(pid, :speculative_publication) end)
                 Commands.after_response(fn -> send(pid, :durable_denial) end)
                 Repo.rollback(:forced_failure)
               end,
               fn -> :refused end
             )

    assert Repo.get!(User, owner.id).content_read
    refute_receive :speculative_publication
    assert_receive :durable_denial
  end

  test "publications run in order after successful commit and nested commands share authority lock" do
    caller = user_fixture(%{role: "owner"}) |> Scope.for_user()
    pid = self()

    assert :done =
             Commands.run(
               caller,
               &Access.allowed?(&1, :access_manage),
               fn ->
                 Commands.after_commit(fn ->
                   send(pid, {:publication, 1, Repo.in_transaction?()})
                 end)

                 assert :nested =
                          Commands.run(
                            caller,
                            &Access.allowed?(&1, :access_manage),
                            fn ->
                              Commands.after_commit(fn ->
                                send(pid, {:publication, 2, Repo.in_transaction?()})
                              end)

                              :nested
                            end,
                            fn -> :denied end
                          )

                 refute_receive {:publication, _, _}
                 :done
               end,
               fn -> :denied end
             )

    assert_receive {:publication, 1, false}
    assert_receive {:publication, 2, false}
  end

  test "a nested validation rollback preserves its response and discards all writes and publications" do
    owner = user_fixture(%{role: "owner"})
    caller = Scope.for_user(owner)
    pid = self()
    response = %{status: 422, errors: %{name: ["can't be blank"]}}

    assert ^response =
             Commands.run(
               caller,
               &Access.allowed?(&1, :access_manage),
               fn ->
                 Repo.update!(Ecto.Changeset.change(owner, content_read: false))
                 Commands.after_commit(fn -> send(pid, :rolled_back_validation_publication) end)
                 assert {:error, :invalid} = Repo.transact(fn -> {:error, :invalid} end)
                 Commands.after_response(fn -> send(pid, :validation_denial) end)
                 response
               end,
               fn -> :refused end
             )

    assert Repo.get!(User, owner.id).content_read
    refute_receive :rolled_back_validation_publication
    assert_receive :validation_denial
  end

  test "a revoked caller never executes a callback and cannot schedule publication" do
    owner = user_fixture(%{role: "owner"})
    caller = Scope.for_user(owner)
    Repo.update!(Ecto.Changeset.change(owner, status: "suspended"))

    assert :denied =
             Commands.run(
               caller,
               &Access.allowed?(&1, :access_manage),
               fn ->
                 flunk("revoked command executed")
               end,
               fn -> :denied end
             )
  end

  test "unmanaged surrounding transaction rollback cannot leak cache publication" do
    pid = self()
    caller = user_fixture(%{role: "owner"}) |> Scope.for_user()

    assert {:error, :forced_failure} =
             Repo.transact(fn ->
               Commands.after_commit(fn -> send(pid, :unmanaged_publication) end)

               Commands.run(
                 caller,
                 &Access.allowed?(&1, :access_manage),
                 fn ->
                   Commands.after_commit(fn -> send(pid, :nested_unmanaged_publication) end)
                 end,
                 fn -> :denied end
               )

               {:error, :forced_failure}
             end)

    refute_receive :unmanaged_publication
    refute_receive :nested_unmanaged_publication
    assert Commands.after_commit(fn -> :ordinary_publication end) == :ordinary_publication
  end
end
