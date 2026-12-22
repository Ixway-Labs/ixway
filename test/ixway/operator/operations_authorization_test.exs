defmodule Ixway.Operator.OperationsAuthorizationTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Accounts, Automation}
  alias Ixway.Operator.{Operation, Operations}

  test "a forged role on a member scope cannot request deployment maintenance" do
    user = user_fixture(%{role: "member"})

    scope = %{
      Accounts.Scope.for_user(user)
      | role: "operator",
        permissions: MapSet.new([:maintenance_run])
    }

    assert {:error, :forbidden} = Operations.request(scope, "audit", %{}, "test")
    assert Repo.aggregate(Operation, :count) == 0
  end

  test "queued maintenance checks admission again after the human requester is suspended" do
    user = user_fixture()
    scope = Accounts.Scope.for_user(user)
    {:ok, operation} = Operations.request(scope, "audit", %{}, "test")
    assert operation.requested_by_id == user.id
    assert operation.params["authority_session_id"] == scope.auth_session_id
    Repo.update!(change(user, status: "suspended", access_version: user.access_version + 1))
    assert :ok = Operations.perform(operation.id)
    result = Repo.get!(Operation, operation.id)
    assert result.status == "failed" and result.error_code == "authority_revoked"
  end

  test "logout invalidates the queued job's initiating session" do
    user = user_fixture()
    scope = Accounts.Scope.for_user(user)
    {:ok, operation} = Operations.request(scope, "verify_chain", %{}, "test")
    Repo.delete_all(from t in Accounts.UserToken, where: t.id == ^scope.auth_session_id)
    assert :ok = Operations.perform(operation.id)
    assert Repo.get!(Operation, operation.id).error_code == "authority_revoked"
  end

  test "a named automation identity is reloaded at execution and revocation blocks queued work" do
    expiry = DateTime.add(DateTime.utc_now(:second), 60)

    {:ok, identity, token} =
      Automation.provision(
        "operations-#{System.unique_integer([:positive])}",
        [:maintenance_run],
        [],
        expiry,
        global: true
      )

    scope = Automation.authenticate(token)
    assert Access.allowed?(scope, :maintenance_run)
    {:ok, operation} = Operations.request(scope, "audit", %{}, "test")
    assert operation.requested_by_id == nil
    assert operation.params["authority_actor_id"] == identity.id
    assert {:ok, _} = Automation.revoke(identity.id, identity.revision)
    assert :ok = Operations.perform(operation.id)
    assert Repo.get!(Operation, operation.id).error_code == "authority_revoked"
  end

  test "an explicitly named system maintenance request retains authority" do
    {:ok, operation} =
      Operations.request(Access.deployment_operator(), "verify_chain", %{}, "test")

    assert operation.params["authority_actor_type"] == "system"
    assert :ok = Operations.perform(operation.id)
    assert Repo.get!(Operation, operation.id).status == "succeeded"
  end

  # Refresh provider pricing only appends effective-dated catalogue rows, so
  # Finance may run it. Nothing else in the maintenance list opens to the
  # pricing capability.
  describe "Refresh provider pricing under the pricing capability" do
    test "Finance may request it, and it is still authorized when it runs" do
      user = user_fixture(%{role: "finance"})
      scope = Accounts.Scope.for_user(user)
      refute Access.allowed?(scope, :maintenance_run)

      {:ok, operation} =
        Operations.request(
          scope,
          "pricing_seed",
          %{"dry_run" => true, "confirmation" => "pricing_seed"},
          "test"
        )

      assert :ok = Operations.perform(operation.id)
      assert Repo.get!(Operation, operation.id).status == "succeeded"
    end

    test "Finance may not request any other maintenance" do
      scope = Accounts.Scope.for_user(user_fixture(%{role: "finance"}))

      for kind <- ~w(audit verify_chain rollups_rebuild) do
        assert {:error, :forbidden} = Operations.request(scope, kind, %{}, "test")
      end

      assert Repo.aggregate(Operation, :count) == 0
    end

    test "a role with neither capability may not request it" do
      scope = Accounts.Scope.for_user(user_fixture(%{role: "analyst"}))

      assert {:error, :forbidden} =
               Operations.request(
                 scope,
                 "pricing_seed",
                 %{"dry_run" => true, "confirmation" => "pricing_seed"},
                 "test"
               )
    end
  end
end
