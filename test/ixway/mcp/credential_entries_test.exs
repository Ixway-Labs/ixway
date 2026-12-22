defmodule Ixway.MCP.CredentialEntriesTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures

  alias Ixway.Access
  alias Ixway.Accounts.{AccessAudit, Scope, UserToken}
  alias Ixway.MCP.{Context, CredentialEntries, CredentialEntry, Grant, Tokens}
  alias Ixway.Operator.{Secret, SecretChange, Secrets}

  setup do
    user = user_fixture(%{role: "owner"})
    scope = Scope.for_user(user)
    {token, context} = token_context(user, scope)
    %{user: user, scope: scope, token: token, context: context}
  end

  defp token_context(user, scope) do
    {:ok, token, _plaintext} =
      Tokens.create(scope, %{name: "Harness", scopes: ["self:read"], all_projects: true})

    {token,
     %Context{
       scope: Access.scope(%{id: user.id}),
       grant: %Grant{
         token_id: token.id,
         user_id: user.id,
         name: token.name,
         scopes: MapSet.new([:admin_read]),
         project_ids: :all,
         revision: token.revision,
         expires_at: token.expires_at
       },
       now: DateTime.utc_now(),
       correlation_id: Ecto.UUID.generate()
     }}
  end

  defp create!(context, attrs \\ %{"label" => "OpenAI API key", "purpose" => "provider"}) do
    assert {:ok, entry, "/configure/mcp-changes/credential/" <> raw} =
             CredentialEntries.create(context, attrs)

    {entry, raw}
  end

  defp expire!(entry) do
    Repo.update_all(from(e in CredentialEntry, where: e.id == ^entry.id),
      set: [expires_at: DateTime.add(DateTime.utc_now(:second), -60)]
    )
  end

  describe "create/2" do
    test "stores only the hash of the random part, with a fresh name and a 15-minute life",
         ctx do
      {entry, raw} = create!(ctx.context)

      assert CredentialEntries.raw?(raw)
      assert byte_size(raw) == 43
      saved = Repo.get!(CredentialEntry, entry.id)
      assert saved.entry_hash == :crypto.hash(:sha256, raw)
      refute inspect(Map.from_struct(saved)) =~ raw
      assert saved.user_id == ctx.user.id
      assert saved.token_id == ctx.token.id
      assert saved.label == "OpenAI API key"
      assert saved.purpose == "provider"
      assert saved.secret_name =~ ~r/\Aprovider\.mcp\.[0-9a-f]{10}\z/
      assert saved.secret_name =~ ~r/^[a-z][a-z0-9_.-]{1,63}$/
      assert DateTime.diff(saved.expires_at, DateTime.utc_now()) in 840..900

      assert [audit] =
               Repo.all(
                 from a in AccessAudit,
                   where: a.action == "mcp_credential_entry_create" and a.resource_id == ^entry.id
               )

      assert audit.metadata["token_id"] == ctx.token.id
    end

    test "each entry gets its own random part and name", ctx do
      {a, raw_a} = create!(ctx.context)
      {b, raw_b} = create!(ctx.context)
      assert raw_a != raw_b
      assert a.secret_name != b.secret_name
    end

    test "accepts any purpose the secret schema accepts, and no other", ctx do
      for purpose <- ~w(provider export webhook) do
        {entry, _raw} = create!(ctx.context, %{"label" => "Key", "purpose" => purpose})
        assert entry.secret_name =~ ~r/\A#{purpose}\.mcp\./
      end

      assert {:error, "The purpose is not one Ixway stores."} =
               CredentialEntries.create(ctx.context, %{"label" => "Key", "purpose" => "nope"})
    end

    test "needs a label and the token's holder", ctx do
      assert {:error, "The label must be 1 to 120 characters."} =
               CredentialEntries.create(ctx.context, %{"label" => "  "})

      assert {:error, "The label must be 1 to 120 characters."} =
               CredentialEntries.create(ctx.context, %{"label" => String.duplicate("a", 121)})

      other = Access.scope(%{id: user_fixture().id})

      assert {:error, "This token's holder can no longer store credentials."} =
               CredentialEntries.create(%{ctx.context | scope: other}, %{"label" => "Key"})
    end
  end

  describe "fetch_open/2" do
    test "opens for the holder only; a malformed, unknown or other person's entry is not found",
         ctx do
      {entry, raw} = create!(ctx.context)
      assert {:ok, %CredentialEntry{id: id}} = CredentialEntries.fetch_open(ctx.scope, raw)
      assert id == entry.id

      other = Scope.for_user(user_fixture(%{role: "owner"}))
      assert CredentialEntries.fetch_open(other, raw) == {:error, :not_found}
      assert CredentialEntries.fetch_open(ctx.scope, "short") == {:error, :not_found}

      assert CredentialEntries.fetch_open(ctx.scope, String.duplicate("A", 43)) ==
               {:error, :not_found}
    end

    test "an expired entry says so", ctx do
      {entry, raw} = create!(ctx.context)
      expire!(entry)
      assert CredentialEntries.fetch_open(ctx.scope, raw) == {:error, :expired}
    end
  end

  describe "consume/3" do
    test "stores a new secret with source mcp, once", ctx do
      {entry, raw} = create!(ctx.context)

      assert :ok = CredentialEntries.consume(ctx.scope, raw, "sk-test-value-123")

      assert {:ok, "sk-test-value-123"} = Secrets.fetch(entry.secret_name)
      assert %Secret{purpose: "provider"} = Repo.get!(Secret, entry.secret_name)

      assert [%SecretChange{source: "mcp", action: "created"}] =
               Repo.all(from c in SecretChange, where: c.secret_name == ^entry.secret_name)

      assert %CredentialEntry{consumed_at: %DateTime{}} = Repo.get!(CredentialEntry, entry.id)
      assert CredentialEntries.consume(ctx.scope, raw, "another") == {:error, :closed}
      assert {:ok, "sk-test-value-123"} = Secrets.fetch(entry.secret_name)

      audits =
        Repo.all(
          from a in AccessAudit,
            where: a.action == "mcp_credential_entry_store" and a.resource_id == ^entry.id
        )

      assert "stored" in Enum.map(audits, & &1.outcome)
      refute inspect(audits) =~ "sk-test-value-123"
    end

    @tag :regression
    test "a revoked or expired requesting token closes its open pages", ctx do
      {entry, raw} = create!(ctx.context)
      assert {:ok, _entry} = CredentialEntries.fetch_open(ctx.scope, raw)

      assert {:ok, _} = Tokens.revoke(ctx.scope, ctx.token.id)

      assert CredentialEntries.fetch_open(ctx.scope, raw) == {:error, :closed}
      assert CredentialEntries.consume(ctx.scope, raw, "sk-after-revoke") == {:error, :closed}
      refute Repo.get(Secret, entry.secret_name)

      {_token, context} = token_context(ctx.user, ctx.scope)
      {entry, raw} = create!(context)

      Repo.update_all(from(t in Ixway.MCP.Token, where: t.id == ^context.grant.token_id),
        set: [expires_at: DateTime.add(DateTime.utc_now(:second), -1)]
      )

      assert CredentialEntries.consume(ctx.scope, raw, "sk-after-expiry") == {:error, :closed}
      refute Repo.get(Secret, entry.secret_name)
    end

    test "never overwrites an existing secret", ctx do
      {entry, raw} = create!(ctx.context)

      {:ok, _} =
        Secrets.put(%{name: entry.secret_name, purpose: "provider", value: "already-there"})

      assert CredentialEntries.consume(ctx.scope, raw, "new-value") == {:error, :exists}
      assert {:ok, "already-there"} = Secrets.fetch(entry.secret_name)
      assert %CredentialEntry{consumed_at: nil} = Repo.get!(CredentialEntry, entry.id)
    end

    test "refuses another person, an expired entry and a stale sign-in", ctx do
      {entry, raw} = create!(ctx.context)

      other = Scope.for_user(user_fixture(%{role: "owner"}))
      assert CredentialEntries.consume(other, raw, "value") == {:error, :not_found}

      Repo.update_all(from(t in UserToken, where: t.id == ^ctx.scope.auth_session_id),
        set: [
          authenticated_method: "magic_link",
          mfa_verified_at: nil
        ]
      )

      assert CredentialEntries.consume(ctx.scope, raw, "value") == {:error, :not_assured}

      assert CredentialEntries.consume(Access.scope(%{id: ctx.user.id}), raw, "value") ==
               {:error, :not_assured}

      expire!(entry)
      assert CredentialEntries.consume(ctx.scope, raw, "value") == {:error, :expired}
      refute Repo.get(Secret, entry.secret_name)
    end

    test "needs a value and a role that stores credentials", ctx do
      {_entry, raw} = create!(ctx.context)

      assert {:error, "Paste the credential before saving."} =
               CredentialEntries.consume(ctx.scope, raw, "")

      member = user_fixture(%{role: "member"})
      member_scope = Scope.for_user(member)
      {_token, member_context} = token_context(member, member_scope)
      {entry, raw} = create!(member_context)

      assert CredentialEntries.consume(member_scope, raw, "value") == {:error, :forbidden}
      refute Repo.get(Secret, entry.secret_name)
      assert %CredentialEntry{consumed_at: nil} = Repo.get!(CredentialEntry, entry.id)
    end
  end

  describe "status/2" do
    test "waiting, stored and expired, for the holder's token only", ctx do
      {entry, raw} = create!(ctx.context)
      assert CredentialEntries.status(ctx.context, entry.id) == {:ok, :waiting}

      :ok = CredentialEntries.consume(ctx.scope, raw, "value")
      assert CredentialEntries.status(ctx.context, entry.id) == {:ok, :stored}

      {expired, _raw} = create!(ctx.context)
      expire!(expired)
      assert CredentialEntries.status(ctx.context, expired.id) == {:ok, :expired}

      other = user_fixture(%{role: "owner"})
      {_token, other_context} = token_context(other, Scope.for_user(other))
      assert CredentialEntries.status(other_context, entry.id) == {:error, :not_found}
      assert CredentialEntries.status(ctx.context, "nope") == {:error, :not_found}
    end
  end
end
