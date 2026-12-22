defmodule Ixway.Operator.SecretAuthorizationTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.Access
  alias Ixway.Accounts.AccessAudit
  alias Ixway.Operator.{Secret, Secrets, SecretsCache}

  setup do
    on_exit(fn -> SecretsCache.delete("authorized-provider") end)
    %{scope: Access.scope(user_fixture())}
  end

  test "checked secret changes require recent MFA and current operator authority", %{scope: scope} do
    attrs = %{name: "authorized-provider", purpose: "provider", credential: "fixture-private-key"}
    member = user_fixture(%{role: "member"})
    assert {:error, :forbidden} = Secrets.put_checked(Access.scope(member), attrs, "test")
    assert Repo.get(Secret, attrs.name) == nil
    assert :error = Secrets.fetch(attrs.name)

    assert {:ok, saved} = Secrets.put_checked(scope, attrs, "test")
    assert saved.updated_by_id == scope.user.id
    assert {:ok, "fixture-private-key"} = Secrets.fetch(attrs.name)
    refute inspect(Repo.all(AccessAudit)) =~ "fixture-private-key"

    Repo.update!(Ecto.Changeset.change(scope.user, role: "member"))

    assert {:error, :forbidden} =
             Secrets.put_checked(scope, %{attrs | credential: "forged-key"}, "test")

    assert {:error, :forbidden} = Secrets.delete_checked(scope, attrs.name, "test")
    assert {:ok, "fixture-private-key"} = Secrets.fetch(attrs.name)
    assert {:ok, "fixture-private-key"} = Secrets.decrypt(Repo.get!(Secret, attrs.name))
  end

  test "session expiry and suspension cannot publish a secret through a stale caller", %{
    scope: scope
  } do
    attrs = %{name: "authorized-provider", purpose: "provider", credential: "private-value"}
    Repo.update!(Ecto.Changeset.change(scope.user, status: "suspended"))
    assert {:error, :forbidden} = Secrets.put_checked(scope, attrs)
    assert Repo.get(Secret, attrs.name) == nil
    assert :error = Secrets.fetch(attrs.name)
  end

  test "a primary-authenticated operator cannot manage secrets without persisted MFA", %{
    scope: scope
  } do
    Repo.update_all(from(t in Ixway.Accounts.UserToken, where: t.id == ^scope.auth_session_id),
      set: [mfa_verified_at: nil]
    )

    assert {:error, :forbidden} =
             Secrets.put_checked(
               scope,
               %{name: "authorized-provider", purpose: "provider", credential: "unassured-value"}
             )

    assert Repo.get(Secret, "authorized-provider") == nil
    assert :error = Secrets.fetch("authorized-provider")
  end

  test "malformed secret identifiers cannot crash or inject plaintext into an authorization audit",
       %{scope: scope} do
    assert {:error, changeset} =
             Secrets.put_checked(
               scope,
               %{
                 name: %{"private" => "do-not-audit"},
                 purpose: "provider",
                 credential: "do-not-audit"
               }
             )

    assert errors_on(changeset).name
    assert {:error, :not_found} = Secrets.delete_checked(scope, %{"private" => "do-not-audit"})
    refute inspect(Repo.all(AccessAudit)) =~ "do-not-audit"
  end

  test "deletion publishes only an authorized committed removal", %{scope: scope} do
    {:ok, _} =
      Secrets.put_checked(
        scope,
        %{name: "authorized-provider", purpose: "provider", credential: "private-value"}
      )

    assert {:ok, _} = Secrets.delete_checked(scope, "authorized-provider")
    assert :error = Secrets.fetch("authorized-provider")
    assert Repo.get(Secret, "authorized-provider") == nil
    assert {:error, :not_found} = Secrets.delete_checked(scope, "authorized-provider")
  end

  test "a caller's outer rollback cannot publish newly authorized plaintext", %{scope: scope} do
    attrs = %{name: "authorized-provider", purpose: "provider", credential: "rolled-back-value"}

    assert {:error, :cancelled} =
             Repo.transaction(fn ->
               assert {:ok, _} = Secrets.put_checked(scope, attrs)
               assert :error = Secrets.fetch(attrs.name)
               Repo.rollback(:cancelled)
             end)

    assert Repo.get(Secret, attrs.name) == nil
    assert :error = Secrets.fetch(attrs.name)
  end

  test "managed commands publish secrets only after the enclosing commit", %{scope: scope} do
    attrs = %{name: "authorized-provider", purpose: "provider", credential: "managed-value"}

    assert {:ok, _} =
             Ixway.Commands.run(
               scope,
               fn _ -> true end,
               fn ->
                 result = Secrets.put_checked(scope, attrs)
                 assert :error = Secrets.fetch(attrs.name)
                 result
               end,
               fn -> {:error, :forbidden} end
             )

    assert {:ok, "managed-value"} = Secrets.fetch(attrs.name)

    assert {:error, :forbidden} =
             Ixway.Commands.run(
               scope,
               fn _ -> true end,
               fn ->
                 assert {:ok, _} = Secrets.delete_checked(scope, attrs.name)
                 assert {:ok, "managed-value"} = Secrets.fetch(attrs.name)
                 Repo.rollback(:cancelled)
               end,
               fn -> {:error, :forbidden} end
             )

    assert {:ok, "managed-value"} = Secrets.fetch(attrs.name)
    assert Repo.get(Secret, attrs.name)
  end

  test "nested validation and missing-secret failures retain safe responses and denial audits", %{
    scope: scope
  } do
    assert {:error, changeset} =
             Ixway.Commands.run(
               scope,
               fn _ -> true end,
               fn ->
                 Secrets.put_checked(scope, %{
                   name: "authorized-provider",
                   purpose: "unknown-purpose",
                   credential: "never-published"
                 })
               end,
               fn -> {:error, :forbidden} end
             )

    assert errors_on(changeset).purpose

    assert {:error, :not_found} =
             Ixway.Commands.run(
               scope,
               fn _ -> true end,
               fn -> Secrets.delete_checked(scope, "authorized-provider") end,
               fn -> {:error, :forbidden} end
             )

    assert :error = Secrets.fetch("authorized-provider")
    refute Repo.get(Secret, "authorized-provider")

    for action <- ["secret_put", "secret_delete"] do
      assert Repo.exists?(
               from a in AccessAudit, where: a.action == ^action and a.outcome == "denied"
             )
    end

    refute inspect(Repo.all(AccessAudit)) =~ "never-published"
  end
end
