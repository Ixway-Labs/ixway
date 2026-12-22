defmodule Ixway.Accounts.AccessMatrixTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures

  alias Ixway.{Access, Execution}
  alias Ixway.Accounts.{AccessGrant, MFA, Scope, UserToken}

  # Product expectations are deliberately independent of Access's role clauses.
  @actions ~w(aggregate_read people_read content_read export_aggregate export_content credential_issue project_configure access_manage secret_manage maintenance_run operator_read operator_manage query_read self_read configure_gateway configure_pricing configure_organization configure_privacy configure_intelligence configure_signin operate_instance)a
  @disclosures ~w(people_read content_read export_aggregate export_content)a
  @sensitive ~w(credential_issue project_configure access_manage secret_manage maintenance_run operator_manage export_content configure_gateway configure_pricing configure_organization configure_privacy configure_intelligence configure_signin operate_instance)a
  # Roles whose authority does not depend on a project grant.
  @org_wide ~w(owner operator finance leader security_admin)
  @finance_never ~w(content_read export_content)a
  @role_permissions %{
    "owner" =>
      ~w(aggregate_read credential_issue project_configure access_manage secret_manage maintenance_run operator_read operator_manage query_read self_read configure_gateway configure_pricing configure_organization configure_privacy configure_intelligence configure_signin operate_instance)a,
    "operator" =>
      ~w(aggregate_read credential_issue project_configure secret_manage maintenance_run operator_read operator_manage query_read self_read configure_gateway configure_pricing configure_organization configure_intelligence configure_signin operate_instance)a,
    "finance" => ~w(aggregate_read query_read self_read configure_pricing)a,
    "leader" => ~w(aggregate_read query_read self_read)a,
    "security_admin" =>
      ~w(aggregate_read query_read self_read access_manage secret_manage configure_privacy configure_signin operator_read)a,
    "project_admin" =>
      ~w(aggregate_read credential_issue project_configure access_manage query_read self_read)a,
    "analyst" => ~w(aggregate_read query_read self_read)a,
    "member" => ~w(credential_issue query_read self_read)a
  }

  setup do
    {:ok, project} =
      Execution.create_project(%{slug: "matrix-#{Ecto.UUID.generate()}", name: "Granted"})

    {:ok, foreign} =
      Execution.create_project(%{slug: "matrix-#{Ecto.UUID.generate()}", name: "Foreign"})

    %{project: project, foreign: foreign}
  end

  test "every product action and role has an explicit expected matrix entry" do
    assert Enum.sort(Access.actions()) == Enum.sort(@actions)
    assert Enum.sort(Access.roles()) == Enum.sort(Map.keys(@role_permissions))
  end

  test "role bundles and foreign projects do not imply disclosure", ctx do
    for {role, permitted} <- @role_permissions do
      user = account(role, ctx.project.id)
      scope = Scope.for_user(user)

      for action <- @actions do
        assert Access.allowed?(scope, action, ctx.project.id) == action in permitted,
               "#{role}: unexpected #{action} on granted project"

        foreign_permitted = role in @org_wide and action in permitted

        assert Access.allowed?(scope, action, ctx.foreign.id) == foreign_permitted,
               "#{role}: unexpected #{action} on foreign project"
      end

      refute Access.allowed?(scope, :unrecognized_action, ctx.project.id)
    end
  end

  test "disclosures are independent for every combination", ctx do
    for {role, _} <- @role_permissions do
      user = account(role, ctx.project.id)
      global? = role in @org_wide

      record =
        if global?,
          do: user,
          else: Repo.get_by!(AccessGrant, user_id: user.id, project_id: ctx.project.id)

      for mask <- 0..15 do
        flags =
          @disclosures
          |> Enum.with_index()
          |> Map.new(fn {field, bit} -> {field, Bitwise.band(mask, Bitwise.bsl(1, bit)) != 0} end)

        Repo.update!(Ecto.Changeset.change(Repo.reload!(record), flags))
        scope = Scope.for_user(user)

        for action <- @disclosures do
          expected = flags[action] and not (role == "finance" and action in @finance_never)

          assert Access.allowed?(scope, action, ctx.project.id) == expected,
                 "#{role} disclosure combination #{mask}: #{action}"

          assert Access.allowed?(scope, action, ctx.foreign.id) == (global? and expected),
                 "#{role} foreign disclosure combination #{mask}: #{action}"
        end
      end
    end
  end

  test "enrolled sensitive role authority requires both persisted password and MFA freshness",
       ctx do
    for {role, permitted} <- @role_permissions do
      user = account(role, ctx.project.id)
      secret = :crypto.strong_rand_bytes(20)

      Repo.update!(
        Ecto.Changeset.change(user,
          totp_secret: MFA.encrypt(secret, user.id)
        )
      )

      if role in @org_wide do
        Repo.update!(Ecto.Changeset.change(user, export_content: true))
      else
        grant = Repo.get_by!(AccessGrant, user_id: user.id, project_id: ctx.project.id)
        Repo.update!(Ecto.Changeset.change(grant, export_content: true))
      end

      permitted = if role == "finance", do: permitted, else: [:export_content | permitted]

      for {method, primary_age, factor_age, assured?} <- [
            {"password", 0, 0, true},
            {"password", 601, 601, true},
            {"password", 7_190, 7_190, true},
            {"password", 7_200, 0, false},
            {"password", 0, 7_200, false},
            {"password", 0, nil, false},
            {"magic_link", 0, 0, false},
            {"password", -60, 0, false},
            {"password", 0, -60, false}
          ] do
        now = DateTime.utc_now(:second)

        Repo.update_all(
          from(t in UserToken, where: t.id == ^user.auth_session_id),
          set: [
            authenticated_method: method,
            authenticated_at: DateTime.add(now, -primary_age),
            mfa_verified_at: if(factor_age, do: DateTime.add(now, -factor_age))
          ]
        )

        scope = Scope.for_user(user)

        for action <- @sensitive do
          assert Access.allowed?(scope, action, ctx.project.id) ==
                   (assured? and action in permitted),
                 "#{role} #{method}/#{primary_age}/#{factor_age}: #{action}"
        end
      end
    end
  end

  test "disabled and unknown projects reject every action except authorized configuration", ctx do
    Repo.update!(Ecto.Changeset.change(ctx.project, status: "disabled"))
    unknown = Ecto.UUID.generate()

    for {role, permitted} <- @role_permissions do
      user = account(role, ctx.project.id)
      scope = Scope.for_user(user)

      for action <- @actions do
        expected =
          role in ~w(owner operator) and action == :project_configure and action in permitted

        assert Access.allowed?(scope, action, ctx.project.id) == expected,
               "disabled #{role}: #{action}"

        refute Access.allowed?(scope, action, unknown), "unknown #{role}: #{action}"
      end
    end
  end

  test "inactive accounts, expired grants and revoked sessions deny every project action", ctx do
    for status <- ~w(pending suspended closed) do
      user = account("project_admin", ctx.project.id)
      stale = Scope.for_user(user)
      Repo.update!(Ecto.Changeset.change(user, status: status))
      for action <- @actions, do: refute(Access.allowed?(stale, action, ctx.project.id))
    end

    user = account("project_admin", ctx.project.id)
    stale = Scope.for_user(user)
    grant = Repo.get_by!(AccessGrant, user_id: user.id, project_id: ctx.project.id)

    Repo.update!(
      Ecto.Changeset.change(grant, expires_at: DateTime.add(DateTime.utc_now(:second), -1))
    )

    for action <- @actions, do: refute(Access.allowed?(stale, action, ctx.project.id))

    user = account("owner", ctx.project.id)
    stale = Scope.for_user(user)
    Repo.delete_all(from t in UserToken, where: t.id == ^user.auth_session_id)
    for action <- @actions, do: refute(Access.allowed?(stale, action, ctx.project.id))
  end

  defp account(role, project_id) do
    user =
      user_fixture(%{
        role: role,
        people_read: false,
        content_read: false,
        export_aggregate: false,
        export_content: false
      })

    if role not in @org_wide,
      do: Repo.insert!(%AccessGrant{user_id: user.id, project_id: project_id, role: role})

    user
  end
end
