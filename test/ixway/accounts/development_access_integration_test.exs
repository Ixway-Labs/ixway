defmodule Ixway.Accounts.DevelopmentAccessIntegrationTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Accounts}
  alias Ixway.Accounts.{AccessAudit, AccessGrant, MFA, Scope, User, UserToken}

  @source Path.expand("../../../lib/ixway/access.ex", __DIR__)
  @development_access Module.concat(__MODULE__, "CompiledDevelopmentAccess")
  @production_access Module.concat(__MODULE__, "CompiledProductionAccess")

  setup_all do
    source = @source |> File.read!() |> Code.string_to_quoted!(file: @source)

    # Compile the unchanged context into isolated, in-memory test namespaces.
    # Only its module name and compiled policy literal differ. Ixway.Access,
    # Mix.env(), runtime configuration and the live dev build are untouched.
    compile_access(source, @development_access, :dev)
    compile_access(source, @production_access, :prod)

    on_exit(fn ->
      for module <- [@development_access, @production_access] do
        :code.delete(module)
        :code.purge(module)
      end
    end)

    :ok
  end

  for method <- ~w(password magic_link) do
    @method method
    test "compiled development permits a real access mutation with recent #{@method} and no factor" do
      scope = primary_scope("owner", @method)
      target = account("member")
      owner_before = Repo.get!(User, scope.user.id)
      session_before = Repo.get!(UserToken, scope.auth_session_id)

      assert access(@development_access, :development_owner?, [scope])
      assert access(@development_access, :allowed?, [scope, :access_manage])

      for module <- [Access, @production_access] do
        refute access(module, :development_owner?, [scope])
        assert access(module, :allowed?, [scope, :access_manage]) == (@method == "password")
        other_target = account("member")

        if @method == "password" do
          assert {:ok, updated} = update_target(module, scope, other_target)
          assert updated.self_content
        else
          assert {:error, :forbidden} = update_target(module, scope, other_target)
          assert Repo.get!(User, other_target.id) == other_target
        end
      end

      assert {:ok, updated} = update_target(@development_access, scope, target)
      assert updated.self_content
      assert updated.access_version == target.access_version + 1
      assert updated.role == "member"
      assert Repo.get!(User, scope.user.id) == owner_before
      assert Repo.get!(UserToken, scope.auth_session_id) == session_before
      assert_no_factor(scope)
      assert_no_disclosure(scope)

      assert Repo.exists?(
               from a in AccessAudit,
                 where:
                   a.actor_id == ^scope.user.id and a.resource_id == ^target.id and
                     a.action == "access_update" and a.outcome == "allowed"
             )
    end
  end

  test "development still checks the target revision inside the real mutation transaction" do
    scope = primary_scope("owner", "magic_link")
    stale = account("member")
    current = Repo.update!(change(stale, access_version: stale.access_version + 1))

    assert access(@development_access, :allowed?, [scope, :access_manage])
    assert {:error, :stale_version} = update_target(@development_access, scope, stale)
    assert Repo.get!(User, current.id) == current
    assert {:ok, updated} = update_target(@development_access, scope, current)
    assert updated.access_version == current.access_version + 1
    assert updated.self_content
    assert_no_factor(scope)
  end

  for withdrawal <- [
        :stale_primary,
        :future_primary,
        :legacy_primary,
        :demoted,
        :suspended,
        :revoked_session,
        :expired_session,
        :unconfirmed,
        :enrolled
      ] do
    @withdrawal withdrawal
    test "compiled development rejects persisted #{@withdrawal} despite cached owner authority" do
      scope = primary_scope("owner", "password")
      target = account("member")
      assert access(@development_access, :allowed?, [scope, :access_manage])
      withdraw(scope, @withdrawal)

      supplied = %{
        scope
        | authenticated_at: DateTime.utc_now(:second),
          authenticated_method: "password",
          mfa_verified_at: DateTime.utc_now(:second)
      }

      refute access(@development_access, :allowed?, [supplied, :access_manage])
      assert {:error, :forbidden} = update_target(@development_access, supplied, target)
      assert Repo.get!(User, target.id) == target
      refute Repo.exists?(from t in UserToken, where: t.context == "mfa_proof")
    end
  end

  test "development never promotes persisted nonowners or manufactures disclosure from supplied fields" do
    for role <- ~w(operator project_admin analyst member) do
      scope = primary_scope(role, "password")
      target = account("member")

      forged = %{
        scope
        | role: "owner",
          permissions: MapSet.new(Access.actions()),
          mfa_verified_at: DateTime.utc_now(:second),
          user: %{
            scope.user
            | role: "owner",
              people_read: true,
              content_read: true,
              export_aggregate: true,
              export_content: true,
              mfa_verified_at: DateTime.utc_now(:second)
          }
      }

      current = access(@development_access, :current, [forged])
      assert current.role == role
      refute current.mfa_verified_at
      refute access(@development_access, :development_owner?, [forged])
      assert {:error, :forbidden} = update_target(@development_access, forged, target)
      assert Repo.get!(User, target.id) == target
      assert_no_factor(current)
      assert_no_disclosure(forged)
    end
  end

  test "missing malformed unknown and borrowed source sessions cannot authorize a development mutation" do
    scope = primary_scope("owner", "magic_link")
    other = primary_scope("owner", "magic_link")
    target = account("member")

    for id <- [nil, "invalid-session", Ecto.UUID.generate(), other.auth_session_id] do
      supplied = %{
        scope
        | auth_session_id: id,
          authenticated_at: DateTime.utc_now(:second),
          mfa_verified_at: DateTime.utc_now(:second)
      }

      refute access(@development_access, :allowed?, [supplied, :access_manage])
      assert {:error, :forbidden} = update_target(@development_access, supplied, target)
      assert Repo.get!(User, target.id) == target
    end

    assert_no_factor(scope)
  end

  test "actual TOTP enrollment revokes the optional path and fresh password plus TOTP works in every build" do
    scope = primary_scope("owner", "password")
    target = account("member")
    assert access(@development_access, :allowed?, [scope, :access_manage])
    {:ok, enrollment} = MFA.begin_enrollment(scope, valid_user_password())
    factor = Base.decode32!(enrollment.secret, padding: false)
    {:ok, proven} = MFA.confirm_enrollment(scope, MFA.code(factor))

    refute access(@development_access, :development_owner?, [scope])
    assert {:error, :forbidden} = update_target(@development_access, scope, target)
    assert Repo.get!(User, target.id) == target
    assert is_binary(Repo.get!(User, scope.user.id).totp_secret)

    token = Accounts.generate_user_session_token(proven)
    assert is_binary(token)
    {current_user, _} = Accounts.get_user_by_session_token(token)
    current = Scope.for_user(current_user)
    assert current.authenticated_method == "password"
    assert %DateTime{} = current.mfa_verified_at

    for module <- [@development_access, @production_access, Access] do
      refute access(module, :development_owner?, [current])
      assert access(module, :allowed?, [current, :access_manage])
      latest = Repo.get!(User, target.id)
      assert {:ok, updated} = update_target(module, current, latest)
      assert updated.access_version == latest.access_version + 1
    end
  end

  defp compile_access(
         {:defmodule, metadata, [{:__aliases__, _, [:Ixway, :Access]}, [do: body]]},
         module,
         environment
       ) do
    {pinned, replacements} =
      Macro.prewalk(body, 0, fn
        {:@, meta, [{:build_environment, attribute_meta, [original]}]}, count ->
          assert Macro.to_string(original) == "Mix.env()"
          {{:@, meta, [{:build_environment, attribute_meta, [environment]}]}, count + 1}

        node, count ->
          {node, count}
      end)

    assert replacements == 1

    assert [{^module, _bytecode}] =
             Code.compile_quoted({:defmodule, metadata, [module, [do: pinned]]}, @source)
  end

  defp primary_scope(role, method) do
    user = account(role)
    primary = authenticate(user, method)
    token = Accounts.generate_user_session_token(primary)
    assert is_binary(token)
    {current, _} = Accounts.get_user_by_session_token(token)
    scope = Scope.for_user(current)
    assert scope.authenticated_method == method
    assert_no_factor(scope)
    scope
  end

  defp account(role) do
    unconfirmed_user_fixture(%{
      role: role,
      people_read: false,
      content_read: false,
      export_aggregate: false,
      export_content: false
    })
    |> User.password_changeset(%{password: valid_user_password()})
    |> put_change(:confirmed_at, DateTime.utc_now(:second))
    |> Repo.update!()
  end

  defp authenticate(user, "password") do
    authenticated = Accounts.get_user_by_email_and_password(user.email, valid_user_password())
    assert authenticated.id == user.id

    # The password controller assigns the verified primary event before
    # issuing the persisted session; no MFA proof or timestamp is supplied.
    %{
      authenticated
      | authenticated_method: "password",
        authenticated_at: DateTime.utc_now(:second)
    }
  end

  defp authenticate(user, "magic_link") do
    {token, row} = UserToken.build_email_token(user, "login")
    Repo.insert!(row)
    {:ok, {authenticated, _}} = Accounts.login_user_by_magic_link(token)
    authenticated
  end

  defp update_target(module, scope, target),
    do:
      access(module, :update_user, [
        scope,
        target.id,
        %{self_content: true},
        target.access_version
      ])

  defp access(module, function, args), do: apply(module, function, args)

  defp assert_no_factor(scope) do
    refute Repo.get!(User, scope.user.id).totp_secret
    refute Repo.get!(UserToken, scope.auth_session_id).mfa_verified_at

    refute Repo.exists?(
             from t in UserToken, where: t.user_id == ^scope.user.id and t.context == "mfa_proof"
           )
  end

  defp assert_no_disclosure(scope) do
    for action <- [:people_read, :content_read, :export_aggregate, :export_content],
        do: refute(access(@development_access, :allowed?, [scope, action]))

    refute Repo.exists?(from g in AccessGrant, where: g.user_id == ^scope.user.id)
  end

  defp withdraw(scope, :stale_primary),
    do: update_session(scope, authenticated_at: DateTime.add(DateTime.utc_now(:second), -7201))

  defp withdraw(scope, :future_primary),
    do: update_session(scope, authenticated_at: DateTime.add(DateTime.utc_now(:second), 60))

  defp withdraw(scope, :legacy_primary), do: update_session(scope, authenticated_method: "legacy")

  defp withdraw(scope, :revoked_session),
    do: Repo.delete!(Repo.get!(UserToken, scope.auth_session_id))

  defp withdraw(scope, :expired_session),
    do: update_session(scope, expires_at: DateTime.add(DateTime.utc_now(:second), -1))

  defp withdraw(scope, :demoted), do: update_owner(scope, role: "operator")
  defp withdraw(scope, :suspended), do: update_owner(scope, status: "suspended")
  defp withdraw(scope, :unconfirmed), do: update_owner(scope, confirmed_at: nil)

  defp withdraw(scope, :enrolled),
    do:
      update_owner(scope, totp_secret: MFA.encrypt(:crypto.strong_rand_bytes(20), scope.user.id))

  defp update_owner(scope, attrs),
    do: scope.user.id |> then(&Repo.get!(User, &1)) |> change(attrs) |> Repo.update!()

  defp update_session(scope, attrs),
    do:
      scope.auth_session_id |> then(&Repo.get!(UserToken, &1)) |> change(attrs) |> Repo.update!()
end
