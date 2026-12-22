defmodule Ixway.Accounts.CommandRevocationRaceTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  import Ixway.AccountsFixtures, only: [authenticated_fixture: 1, unique_user_email: 0]
  alias Ixway.{Access, Commands, Repo}
  alias Ixway.Accounts.{Scope, User}

  @moduletag :capture_log

  test "revocation serializes with an in-flight checked command on separate real connections" do
    pool = start_supervised!({Repo, name: nil, pool: DBConnection.ConnectionPool, pool_size: 3})
    original = Repo.put_dynamic_repo(pool)
    owner = actor!("owner")
    operator = actor!("operator")
    owner_scope = Scope.for_user(owner)
    operator_scope = Scope.for_user(operator)
    parent = self()

    on_exit(fn ->
      {:ok, cleanup_pool} =
        Repo.start_link(name: nil, pool: DBConnection.ConnectionPool, pool_size: 1)

      previous = Repo.put_dynamic_repo(cleanup_pool)

      try do
        Repo.delete_all(from u in User, where: u.id in ^[owner.id, operator.id])

        Repo.delete_all(
          from a in Ixway.Accounts.AccessAudit, where: a.resource_id == ^operator.id
        )
      after
        Repo.put_dynamic_repo(previous)
        Supervisor.stop(cleanup_pool)
      end
    end)

    command =
      Task.async(fn ->
        Repo.put_dynamic_repo(pool)

        Commands.run(
          operator_scope,
          &Access.allowed?(&1, :maintenance_run),
          fn ->
            send(parent, :command_authorized)

            receive do
              :finish_command -> :finished
            after
              3000 -> flunk("command was not released")
            end
          end,
          fn -> :denied end
        )
      end)

    assert_receive :command_authorized, 3000

    revoke =
      Task.async(fn ->
        Repo.put_dynamic_repo(pool)
        send(parent, :revocation_started)

        result =
          Access.update_user(
            owner_scope,
            operator.id,
            %{status: "suspended"},
            operator.access_version
          )

        send(parent, :revocation_committed)
        result
      end)

    assert_receive :revocation_started
    refute_receive :revocation_committed, 100
    send(command.pid, :finish_command)
    assert Task.await(command, 3000) == :finished
    assert {:ok, %{status: "suspended"}} = Task.await(revoke, 3000)
    assert_receive :revocation_committed

    assert Commands.run(
             operator_scope,
             &Access.allowed?(&1, :maintenance_run),
             fn -> flunk("revoked caller executed") end,
             fn -> :denied end
           ) == :denied

    Repo.put_dynamic_repo(original)
  end

  defp actor!(role) do
    %User{}
    |> User.email_changeset(%{email: unique_user_email()})
    |> Ecto.Changeset.change(
      role: role,
      status: "active",
      confirmed_at: DateTime.utc_now(:second)
    )
    |> Repo.insert!()
    |> authenticated_fixture()
  end
end
