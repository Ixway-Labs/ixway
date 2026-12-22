defmodule Ixway.MCP.TokensTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures

  alias Ixway.{Access, Accounts, Execution}
  alias Ixway.Accounts.{AccessAudit, AccessGrant, Scope, UserToken}
  alias Ixway.MCP.{Grant, Token, Tokens}

  setup do
    owner = user_fixture(%{role: "owner", people_read: false, content_read: false})
    member = user_fixture(%{role: "member"})
    {:ok, alpha} = Execution.create_project(%{name: "MCP Alpha", slug: unique_name()})
    {:ok, beta} = Execution.create_project(%{name: "MCP Beta", slug: unique_name()})
    Repo.insert!(%AccessGrant{user_id: member.id, project_id: alpha.id, role: "member"})

    %{
      owner: owner,
      member: member,
      owner_scope: Scope.for_user(owner),
      member_scope: Scope.for_user(member),
      alpha: alpha,
      beta: beta
    }
  end

  defp unique_name, do: "mcp-#{System.unique_integer([:positive])}"

  defp attrs(overrides \\ %{}),
    do: Map.merge(%{name: "Laptop", scopes: ["self:read"], all_projects: true}, overrides)

  test "issuance binds the caller, returns the plaintext once and persists only its hash", ctx do
    forged = %{
      user_id: ctx.owner.id,
      token_hash: "forged",
      status: "revoked",
      revision: 9,
      last_used_at: DateTime.utc_now(:second)
    }

    assert {:ok, meta, token} =
             Tokens.create(
               ctx.member_scope,
               Map.merge(attrs(%{scopes: [:findings, "self:read"]}), forged)
             )

    assert token =~ ~r/\Aixm_[A-Za-z0-9_-]{43}\z/
    row = Repo.get!(Token, meta.id)
    assert row.user_id == ctx.member.id
    assert row.token_hash == :crypto.hash(:sha256, token)
    assert row.status == "active" and row.revision == 1 and is_nil(row.last_used_at)
    assert row.scopes == ["self:read", "findings"]
    assert DateTime.diff(row.expires_at, DateTime.utc_now(:second), :day) in 29..30

    refute inspect(row) =~ "token_hash"
    refute Map.has_key?(meta, :token_hash)
    assert [listed] = Tokens.list(ctx.member_scope)
    assert listed == meta
    refute inspect(Tokens.list(ctx.member_scope)) =~ token
    assert Tokens.list(ctx.owner_scope) == []

    # The plaintext appears nowhere in storage.
    for table <- ~w(mcp_tokens account_access_audits) do
      %{rows: rows} = Repo.query!("SELECT row_to_json(t)::text FROM #{table} t")
      refute Enum.any?(rows, fn [json] -> String.contains?(json, token) end)
    end

    audit =
      Repo.one!(
        from a in AccessAudit, where: a.action == "mcp_token_issue" and a.outcome == "allowed"
      )

    assert audit.actor_id == ctx.member.id and audit.resource_id == meta.id
    assert audit.resource_type == "mcp"
  end

  test "authenticate returns the grant and records use at most once a minute", ctx do
    {:ok, meta, token} =
      Tokens.create(ctx.member_scope, attrs(%{all_projects: false, project_ids: [ctx.alpha.id]}))

    assert {:ok, %Grant{} = grant} = Tokens.authenticate(token)
    assert grant.token_id == meta.id and grant.user_id == ctx.member.id
    assert grant.scopes == MapSet.new([:self_read])
    assert grant.project_ids == [ctx.alpha.id]
    assert grant.revision == 1 and grant.name == "Laptop"

    used = Repo.get!(Token, meta.id).last_used_at
    assert used

    earlier = DateTime.add(used, -30, :second)
    Repo.update_all(from(t in Token, where: t.id == ^meta.id), set: [last_used_at: earlier])
    assert {:ok, _} = Tokens.authenticate(token)
    assert Repo.get!(Token, meta.id).last_used_at == earlier

    stale = DateTime.add(used, -61, :second)
    Repo.update_all(from(t in Token, where: t.id == ^meta.id), set: [last_used_at: stale])
    assert {:ok, _} = Tokens.authenticate(token)
    assert DateTime.after?(Repo.get!(Token, meta.id).last_used_at, stale)

    assert %Scope{actor_id: id, auth_session_id: nil} = Tokens.scope_for(grant)
    assert id == ctx.member.id
    refute Access.assured?(Tokens.scope_for(grant))
  end

  test "authenticate refuses malformed, unknown, revoked and expired tokens and inactive holders",
       ctx do
    {:ok, meta, token} = Tokens.create(ctx.member_scope, attrs())
    "ixm_" <> suffix = token

    for bad <- [
          nil,
          42,
          %{token: token},
          "",
          "ixm_",
          suffix,
          "ixa_" <> suffix,
          "IXM_" <> suffix,
          token <> "x",
          String.slice(token, 0..-2//1),
          "ixm_" <> String.duplicate("!", 43),
          "ixm_" <> String.duplicate("A", 43),
          " " <> token
        ] do
      assert Tokens.authenticate(bad) == :error, inspect(bad)
    end

    assert {:ok, _} = Tokens.authenticate(token)

    Repo.update!(Ecto.Changeset.change(ctx.member, status: "suspended"))
    assert Tokens.authenticate(token) == :error
    Repo.update!(Ecto.Changeset.change(Repo.reload!(ctx.member), status: "active"))
    assert {:ok, _} = Tokens.authenticate(token)

    Repo.update_all(from(t in Token, where: t.id == ^meta.id),
      set: [expires_at: DateTime.add(DateTime.utc_now(:second), -1)]
    )

    assert Tokens.authenticate(token) == :error

    Repo.update_all(from(t in Token, where: t.id == ^meta.id),
      set: [expires_at: DateTime.add(DateTime.utc_now(:second), 3600)]
    )

    assert {:ok, _} = Tokens.authenticate(token)
    assert {:ok, revoked} = Tokens.revoke(ctx.member_scope, meta.id)
    assert revoked.effective_status == "revoked" and revoked.revision == 2
    assert Tokens.authenticate(token) == :error
  end

  test "scope_for refuses after revocation, expiry, a revision change or account suspension",
       ctx do
    {:ok, meta, token} = Tokens.create(ctx.member_scope, attrs())
    {:ok, grant} = Tokens.authenticate(token)
    assert %Scope{} = Tokens.scope_for(grant)

    assert Tokens.scope_for(%{grant | revision: 2}) == nil
    assert Tokens.scope_for(%{grant | user_id: ctx.owner.id}) == nil
    assert Tokens.scope_for(%{grant | token_id: "not-a-uuid"}) == nil
    assert Tokens.scope_for(%{grant | token_id: Ecto.UUID.generate()}) == nil
    assert Tokens.scope_for(nil) == nil

    Repo.update_all(from(t in Token, where: t.id == ^meta.id),
      set: [expires_at: DateTime.add(DateTime.utc_now(:second), -1)]
    )

    assert Tokens.scope_for(grant) == nil

    Repo.update_all(from(t in Token, where: t.id == ^meta.id),
      set: [expires_at: DateTime.add(DateTime.utc_now(:second), 3600)]
    )

    assert %Scope{} = Tokens.scope_for(grant)

    Repo.update_all(from(t in Token, where: t.id == ^meta.id), inc: [revision: 1])
    assert Tokens.scope_for(grant) == nil
    Repo.update_all(from(t in Token, where: t.id == ^meta.id), inc: [revision: -1])
    assert %Scope{} = Tokens.scope_for(grant)

    Repo.update!(Ecto.Changeset.change(ctx.member, status: "suspended"))
    assert Tokens.scope_for(grant) == nil
    Repo.update!(Ecto.Changeset.change(Repo.reload!(ctx.member), status: "active"))
    assert %Scope{} = Tokens.scope_for(grant)

    {:ok, _} = Tokens.revoke(ctx.member_scope, meta.id)
    assert Tokens.scope_for(grant) == nil
  end

  test "issuance requires fresh assurance; listing and revocation do not", ctx do
    {:ok, meta, _token} = Tokens.create(ctx.member_scope, attrs())

    Repo.update_all(from(t in UserToken, where: t.id == ^ctx.member_scope.auth_session_id),
      set: [
        authenticated_method: "magic_link",
        mfa_verified_at: nil
      ]
    )

    forged = %{ctx.member_scope | authenticated_at: DateTime.utc_now(:second)}
    refute Tokens.can_issue?(forged)
    assert {:error, :forbidden} = Tokens.create(forged, attrs())
    assert [%{id: id}] = Tokens.list(forged)
    assert id == meta.id
    assert {:ok, _} = Tokens.revoke(forged, meta.id)

    sessionless = Access.scope(%{id: ctx.member.id})
    assert {:error, :forbidden} = Tokens.create(sessionless, attrs())
    assert {:error, :forbidden} = Tokens.create(nil, attrs())
    assert {:error, :forbidden} = Tokens.create(Access.deployment_operator(), attrs())
    assert {:error, :invalid_input} = Tokens.create(ctx.member_scope, [:not_a_map])
    assert Repo.aggregate(Token, :count) == 1
  end

  test "a person manages only their own tokens", ctx do
    {:ok, meta, token} = Tokens.create(ctx.member_scope, attrs())
    assert {:error, :not_found} = Tokens.revoke(ctx.owner_scope, meta.id)
    assert {:error, :not_found} = Tokens.revoke(ctx.owner_scope, "nope")
    assert {:error, :forbidden} = Tokens.revoke(nil, meta.id)
    assert {:ok, _} = Tokens.authenticate(token)
    assert {:ok, _} = Tokens.revoke(ctx.member_scope, meta.id)
    assert {:error, :revoked} = Tokens.revoke(ctx.member_scope, meta.id)

    assert Repo.exists?(
             from a in AccessAudit,
               where: a.action == "mcp_token_revoke" and a.outcome == "allowed",
               where: a.resource_id == ^meta.id
           )
  end

  test "scopes are required and admin:read needs current Configure read authority", ctx do
    assert {:error, cs} = Tokens.create(ctx.member_scope, attrs(%{scopes: []}))
    assert "select at least one" in errors_on(cs).scopes
    assert {:error, cs} = Tokens.create(ctx.member_scope, attrs(%{scopes: ["admin:write"]}))
    assert "include an unknown scope" in errors_on(cs).scopes
    assert {:error, cs} = Tokens.create(ctx.member_scope, attrs(%{scopes: ["admin:read"]}))
    assert errors_on(cs).scopes |> hd() =~ "admin:read needs"
    refute Tokens.admin_read_eligible?(ctx.member_scope)

    assert Tokens.admin_read_eligible?(ctx.owner_scope)

    assert {:ok, meta, _} =
             Tokens.create(ctx.owner_scope, attrs(%{scopes: ["admin:read", "self:read"]}))

    assert meta.scopes == ["self:read", "admin:read"]

    finance = user_fixture(%{role: "finance", content_read: false, export_content: false})
    assert Tokens.admin_read_eligible?(Scope.for_user(finance))
    assert Repo.aggregate(Token, :count) == 1
  end

  test "admin:plan needs a role that holds some planning action", ctx do
    # Owners and operators configure; a project member may issue keys in
    # their project, which key.create plans.
    assert Tokens.admin_plan_eligible?(ctx.owner_scope)
    assert Tokens.admin_plan_eligible?(ctx.member_scope)

    assert {:ok, meta, _} =
             Tokens.create(ctx.member_scope, attrs(%{scopes: ["self:read", "admin:plan"]}))

    assert meta.scopes == ["self:read", "admin:plan"]

    # Finance configures pricing; security_admin holds only privacy and
    # sign-in, which are never planned; an analyst and a grantless member
    # hold nothing a plan needs.
    finance = Scope.for_user(user_fixture(%{role: "finance"}))
    assert Tokens.admin_plan_eligible?(finance)

    analyst = user_fixture(%{role: "analyst"})
    Repo.insert!(%AccessGrant{user_id: analyst.id, project_id: ctx.alpha.id, role: "analyst"})

    for role_scope <- [
          Scope.for_user(user_fixture(%{role: "security_admin"})),
          Scope.for_user(analyst),
          Scope.for_user(user_fixture(%{role: "member"}))
        ] do
      refute Tokens.admin_plan_eligible?(role_scope)
      assert {:error, cs} = Tokens.create(role_scope, attrs(%{scopes: ["admin:plan"]}))
      assert errors_on(cs).scopes |> hd() =~ "admin:plan needs"
      assert Map.has_key?(Tokens.ineligible_scopes(role_scope), :admin_plan)
    end

    refute Map.has_key?(Tokens.ineligible_scopes(ctx.owner_scope), :admin_plan)
  end

  test "selected projects must be ones the holder can read now", ctx do
    assert {:error, cs} =
             Tokens.create(ctx.member_scope, attrs(%{all_projects: false, project_ids: []}))

    assert "choose all projects or at least one" in errors_on(cs).project_ids

    assert {:error, cs} =
             Tokens.create(
               ctx.member_scope,
               attrs(%{all_projects: false, project_ids: [ctx.alpha.id, ctx.beta.id]})
             )

    assert "include a project you cannot read" in errors_on(cs).project_ids

    assert {:error, cs} =
             Tokens.create(ctx.member_scope, attrs(%{all_projects: false, project_ids: ["x"]}))

    assert errors_on(cs).project_ids != []

    assert {:ok, meta, _} =
             Tokens.create(
               ctx.member_scope,
               attrs(%{all_projects: false, project_ids: [ctx.alpha.id, ctx.alpha.id]})
             )

    assert meta.project_ids == [ctx.alpha.id] and meta.all_projects == false

    assert {:ok, all, _} =
             Tokens.create(
               ctx.member_scope,
               attrs(%{all_projects: true, project_ids: [ctx.beta.id]})
             )

    assert all.project_ids == [] and all.all_projects
  end

  test "expiry is required, defaults to 30 days and may not exceed 90", ctx do
    now = DateTime.utc_now(:second)

    assert {:ok, meta, _} = Tokens.create(ctx.member_scope, attrs(%{expires_in_days: "90"}))
    assert DateTime.diff(meta.expires_at, now, :day) in 89..90

    for bad <- ["91", "0", "-1", "soon", 365] do
      assert {:error, cs} = Tokens.create(ctx.member_scope, attrs(%{expires_in_days: bad}))
      assert errors_on(cs).expires_at != [], inspect(bad)
    end

    for bad <- [nil, DateTime.add(now, -60), DateTime.add(now, 91, :day)] do
      assert {:error, cs} = Tokens.create(ctx.member_scope, attrs(%{expires_at: bad}))
      assert errors_on(cs).expires_at != [], inspect(bad)
    end

    assert {:ok, dated, _} =
             Tokens.create(ctx.member_scope, attrs(%{expires_at: DateTime.add(now, 7, :day)}))

    assert dated.expires_at == DateTime.add(now, 7, :day)

    assert {:error, cs} = Tokens.create(ctx.member_scope, attrs(%{name: "   "}))
    assert errors_on(cs).name != []
  end

  test "account changes that end sessions revoke the person's tokens", ctx do
    {:ok, _, by_password} = Tokens.create(ctx.member_scope, attrs())
    {:ok, _, other} = Tokens.create(ctx.owner_scope, attrs())

    member =
      Repo.reload!(ctx.member) |> Map.put(:auth_session_id, ctx.member_scope.auth_session_id)

    assert {:ok, _} =
             Accounts.update_user_password(member, %{password: valid_user_password()})

    assert Tokens.authenticate(by_password) == :error
    assert {:ok, _} = Tokens.authenticate(other)

    member = user_fixture(%{role: "member"})
    {:ok, _, by_suspension} = Tokens.create(Scope.for_user(member), attrs())

    assert {:ok, _} =
             Access.update_user(
               ctx.owner_scope,
               member.id,
               %{status: "suspended"},
               member.access_version
             )

    reactivated = Repo.reload!(member)

    {:ok, _} =
      Access.update_user(
        ctx.owner_scope,
        member.id,
        %{status: "active"},
        reactivated.access_version
      )

    assert Tokens.authenticate(by_suspension) == :error
    assert {:ok, _} = Tokens.authenticate(other)

    owner_scope = Scope.for_user(ctx.owner)
    {:ok, _, by_factor_reset} = Tokens.create(owner_scope, attrs())
    assert {:ok, _} = Accounts.Admission.reset_mfa(ctx.owner.email, "lost authenticator")
    assert Tokens.authenticate(by_factor_reset) == :error
    assert Tokens.authenticate(other) == :error

    owner = authenticated_fixture(Repo.reload!(ctx.owner))
    {:ok, _, by_recovery} = Tokens.create(Scope.for_user(owner), attrs())
    assert {:ok, _} = Accounts.Admission.recover_owner(owner.email, "owner lost access")
    assert Tokens.authenticate(by_recovery) == :error
  end
end
