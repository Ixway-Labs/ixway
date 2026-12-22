defmodule Ixway.Access.AuditEventsTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Accounts, Commands}
  alias Ixway.Accounts.{AccessAudit, Scope}
  alias Ixway.Operator.{Settings, SettingsCache}

  setup do
    owner = user_fixture(%{role: "owner"}) |> Scope.for_user()

    on_exit(fn ->
      SettingsCache.delete("gateway.raw_capture")
      SettingsCache.delete("audit.retention_days")
    end)

    %{owner: owner}
  end

  test "committed commands have correlated durable decision and transaction receipts", %{
    owner: owner
  } do
    assert :ok =
             Commands.run(
               owner,
               fn _ -> true end,
               fn ->
                 Repo.update!(Ecto.Changeset.change(owner.user, sidebar_mode: "compact"))
                 :ok
               end,
               fn -> :denied end,
               %{action: :audit_qualification}
             )

    rows = Repo.all(from a in AccessAudit, where: a.action == "audit_qualification")
    assert Enum.sort(Enum.map(rows, & &1.outcome)) == ~w(authorized transaction_committed)
    assert [correlation] = Enum.uniq(Enum.map(rows, & &1.correlation_id))
    assert {:ok, ^correlation} = Ecto.UUID.cast(correlation)
    assert Enum.all?(rows, &(&1.event_version == 2 and &1.actor_id == owner.actor_id))
  end

  test "exceptions roll back changes and success receipts, persist failure and preserve the original exception",
       %{owner: owner} do
    assert_raise RuntimeError, "qualification exception", fn ->
      Commands.run(
        owner,
        fn _ -> true end,
        fn ->
          Repo.update!(Ecto.Changeset.change(owner.user, sidebar_mode: "compact"))
          raise "qualification exception"
        end,
        fn -> :denied end,
        %{action: :audit_exception}
      )
    end

    assert Repo.reload!(owner.user).sidebar_mode == owner.user.sidebar_mode

    assert [%{outcome: "failed", metadata: %{"reason" => "exception"}}] =
             Repo.all(from a in AccessAudit, where: a.action == "audit_exception")
  end

  test "an audit storage rejection prevents the sensitive callback from running", %{owner: owner} do
    parent = self()

    assert_raise Postgrex.Error, fn ->
      Commands.run(
        owner,
        fn _ -> true end,
        fn ->
          send(parent, :unrecorded_mutation)
          :ok
        end,
        fn -> :denied end,
        %{action: :audit_rejection, resource: String.duplicate("x", 300)}
      )
    end

    refute_receive :unrecorded_mutation
  end

  test "setting and vault history are linked without copying stored values", %{owner: owner} do
    assert {:ok, _} =
             Commands.run(
               owner,
               fn _ -> true end,
               fn ->
                 Settings.put("gateway.raw_capture", false, owner.actor_id, "qualification")
               end,
               fn -> :denied end,
               %{action: :configuration_save}
             )

    assert {:ok, %{entries: entries}} = Access.audit_log(owner, action: :configuration_save)

    assert Enum.all?(entries, fn entry ->
             [%{kind: "setting", name: "gateway.raw_capture"} = linked] = entry.related_changes
             refute Map.has_key?(linked, :new_value)
             true
           end)
  end

  test "new metadata drops unknown content, redacts structured secrets and validates references",
       %{owner: owner} do
    secret = "sk-proj-" <> String.duplicate("private", 8)

    assert {:ok, row} =
             Access.audit(owner, :audit_metadata, owner.actor_id, :allowed, %{
               reason: "Bearer " <> secret,
               body: "captured content",
               project_id: "not-a-uuid",
               version: -1
             })

    refute inspect(row) =~ secret
    refute inspect(row) =~ "captured content"
    refute Map.has_key?(row.metadata, "project_id")
    refute Map.has_key?(row.metadata, "version")
    assert row.metadata["reason"] =~ "PII"
  end

  test "sessions record issue and explicit logout without storing bearer material", %{
    owner: owner
  } do
    token = Accounts.generate_user_session_token(owner.user)
    assert is_binary(token)
    assert :ok = Accounts.delete_user_session_token(token)
    rows = Repo.all(from a in AccessAudit, where: a.resource_id == ^owner.actor_id)
    assert Enum.any?(rows, &(&1.action == "authentication_login"))
    assert Enum.any?(rows, &(&1.action == "authentication_logout"))
    refute :erlang.term_to_binary(rows) =~ token
  end

  test "same-second pages have no overlaps and invalid filters disclose no entries", %{
    owner: owner
  } do
    for _ <- 1..55, do: Access.audit(owner, :audit_paging, owner.actor_id, :allowed)

    assert {:ok, %{entries: first, next: next}} =
             Access.audit_log(owner, limit: 25, action: :audit_paging)

    assert {:ok, %{entries: second, next: last}} =
             Access.audit_log(owner, limit: 25, action: :audit_paging, after: next)

    assert {:ok, %{entries: third, next: nil}} =
             Access.audit_log(owner, limit: 25, action: :audit_paging, after: last)

    assert length(Enum.uniq_by(first ++ second ++ third, & &1.id)) == 55
    assert {:ok, %{entries: []}} = Access.audit_log(owner, actor_id: "malformed")
    assert {:ok, %{entries: []}} = Access.audit_log(owner, from: "malformed")
  end

  test "audit pruning is independent and never reopens owner bootstrap", %{owner: owner} do
    at = DateTime.add(DateTime.utc_now(:second), -40 * 86_400)

    for action <- ~w(owner.bootstrap audit_old) do
      Repo.insert!(%AccessAudit{
        actor_type: "system",
        action: action,
        outcome: "allowed",
        inserted_at: at
      })
    end

    assert {:error, _} = Settings.put("audit.retention_days", 1)
    assert {:error, _} = Settings.put("audit.retention_days", 29)
    assert {:ok, _} = Settings.put("audit.retention_days", 30)
    assert Access.AuditLog.prune() == 1
    assert Repo.exists?(from a in AccessAudit, where: a.action == "owner.bootstrap")
    assert {:error, :bootstrap_closed} = Access.bootstrap_owner(unique_user_email())
    assert {:ok, _} = Access.audit_log(owner)
  end

  test "a retention stored below the floor is clamped, not honoured or crashed on" do
    recent = DateTime.add(DateTime.utc_now(:second), -5 * 86_400)

    Repo.insert!(%AccessAudit{
      actor_type: "system",
      action: "audit_recent",
      outcome: "allowed",
      inserted_at: recent
    })

    # A value written before the floor existed.
    Repo.insert!(%Ixway.Operator.Setting{key: "audit.retention_days", value: %{"value" => 1}})
    assert Access.AuditLog.prune() == 0
    assert Repo.exists?(from a in AccessAudit, where: a.action == "audit_recent")
  end
end
