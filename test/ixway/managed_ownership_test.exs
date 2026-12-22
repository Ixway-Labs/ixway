defmodule Ixway.ManagedOwnershipTest do
  use Ixway.DataCase, async: false
  import Ixway.AuthorityFixtures
  import Ixway.OIDCFixtures
  alias Ixway.{Accounts, ManagedAuthority, Management}
  alias Ixway.Management.{Authority, Contract}

  setup do
    {source, owner, first} = external_user_fixture()
    second = binding_payload()

    {:ok, receipt} =
      Management.Directory.bind(directory_assertion(source, "directory.bind", second), second)

    publish_fixture(source, [first, second], %{"revision" => 2})

    %{
      source: source,
      owner: owner,
      successor: Accounts.get_user!(receipt["user_id"]),
      bindings: [first, second],
      first_grant: grant(first),
      second_grant: grant(second)
    }
  end

  test "promotion overlaps owners before demotion and never adds disclosure grants", f do
    assert {:ok, initial} = publish(f, 3, 1, [f.first_grant])
    assert initial["ownership"]["effective_grants"] == [f.first_grant]

    assert {:ok, promoted} = publish(f, 4, 2, [f.first_grant, f.second_grant])
    assert length(promoted["ownership"]["effective_grants"]) == 2
    assert Accounts.get_user!(f.owner.id).role == "owner"
    assert Accounts.get_user!(f.successor.id).role == "owner"
    refute Accounts.get_user!(f.successor.id).content_read
    refute Accounts.get_user!(f.successor.id).people_read

    assert {:ok, demoted} = publish(f, 5, 3, [f.second_grant])
    assert demoted["ownership"]["effective_grants"] == [f.second_grant]
    assert Accounts.get_user!(f.owner.id).role == "member"
    assert Accounts.get_user!(f.successor.id).role == "owner"
    assert :ok = ManagedAuthority.inference_ready()
  end

  test "an externally revoked grant cannot regain ownership when eligibility returns", f do
    assert {:ok, _} = publish(f, 3, 1, [f.first_grant, f.second_grant])
    principals = Enum.map(f.bindings, &principal/1)
    denied = List.update_at(principals, 1, &Map.put(&1, "eligible", false))

    assert {:ok, revoked} =
             publish(f, 4, 1, [f.first_grant, f.second_grant], %{"principals" => denied})

    assert revoked["ownership"]["effective_grants"] == [f.first_grant]
    assert Accounts.get_user!(f.successor.id).role == "member"

    assert {:ok, resumed} = publish(f, 5, 1, [f.first_grant, f.second_grant])
    assert resumed["ownership"]["effective_grants"] == [f.first_grant]
    assert Accounts.get_user!(f.successor.id).role == "member"

    new_grant = %{f.second_grant | "grant_id" => Ecto.UUID.generate()}
    assert {:ok, recovered} = publish(f, 6, 2, [f.first_grant, new_grant])
    assert new_grant in recovered["ownership"]["effective_grants"]
    assert Accounts.get_user!(f.successor.id).role == "owner"
  end

  test "an omitted grant is permanently burned even if a newer publication reuses its ID", f do
    assert {:ok, _} = publish(f, 3, 1, [f.first_grant, f.second_grant])
    assert {:ok, _} = publish(f, 4, 2, [f.second_grant])
    assert {:ok, replayed} = publish(f, 5, 3, [f.first_grant, f.second_grant])
    assert replayed["ownership"]["effective_grants"] == [f.second_grant]
    assert Accounts.get_user!(f.owner.id).role == "member"
  end

  test "a membership incarnation change requires an explicit new owner grant", f do
    assert {:ok, _} = publish(f, 3, 1, [f.first_grant, f.second_grant])

    principals =
      f.bindings
      |> Enum.map(&principal/1)
      |> List.update_at(1, &Map.put(&1, "membership_generation", 2))

    assert {:ok, result} =
             publish(f, 4, 1, [f.first_grant, f.second_grant], %{"principals" => principals})

    assert result["ownership"]["effective_grants"] == [f.first_grant]
    assert Accounts.get_user!(f.successor.id).role == "member"
  end

  test "ordinary renewal preserves local non-owner roles and disclosure decisions", f do
    f.successor
    |> Ecto.Changeset.change(role: "operator", content_read: true)
    |> Repo.update!()

    assert {:ok, _} = publish(f, 3, 1, [f.first_grant])
    assert {:ok, _} = publish(f, 4, 1, [f.first_grant])
    assert %{role: "operator", content_read: true} = Accounts.get_user!(f.successor.id)
  end

  test "only a role change invalidates local credential projections", f do
    assert {:ok, _} = publish(f, 3, 1, [f.first_grant])
    Phoenix.PubSub.subscribe(Ixway.PubSub, Ixway.Access.topic())
    assert {:ok, _} = publish(f, 4, 2, [f.first_grant, f.second_grant])
    assert_receive {:access_changed, :all, _}
    assert {:ok, _} = publish(f, 5, 2, [f.first_grant, f.second_grant])
    refute_receive {:access_changed, :all, _}, 50
  end

  test "ordinary demotion removes implicit key authority without revoking the credential", f do
    alias Ixway.Gateway.Keys
    {_, user} = external_session_fixture(hd(f.bindings))

    {:ok, key, _} =
      Keys.create_key(Ixway.Access.scope(user), %{
        name: "owner personal",
        custody_kind: "personal",
        owner_user_id: user.id
      })

    assert {[{_, true}], _} = Keys.load_projection([key.id])
    assert {:ok, _} = publish(f, 3, 1, [f.first_grant, f.second_grant])
    assert {:ok, _} = publish(f, 4, 2, [f.second_grant])
    assert {[{_, false}], _} = Keys.load_projection([key.id])
    assert Repo.get!(Ixway.Gateway.Key, key.id).status == "active"
  end

  test "fresh incarnation recovery does not resurrect credentials or disclosures", f do
    alias Ixway.Gateway.Keys
    assert {:ok, _} = publish(f, 3, 1, [f.first_grant])
    {_, user} = external_session_fixture(hd(f.bindings))

    {:ok, key, _} =
      Keys.create_key(Ixway.Access.scope(user), %{
        name: "old custody",
        owner_user_id: f.owner.id,
        custody_kind: "personal"
      })

    f.owner |> Ecto.Changeset.change(content_read: true) |> Repo.update!()
    principals = Enum.map(f.bindings, &(principal(&1) |> Map.put("membership_generation", 2)))
    fresh = %{f.first_grant | "grant_id" => Ecto.UUID.generate(), "membership_generation" => 2}

    assert {:ok, result} = publish(f, 4, 2, [fresh], %{"principals" => principals})
    assert result["ownership"]["effective_grants"] == [fresh]
    assert %{role: "owner", content_read: false} = Accounts.get_user!(f.owner.id)
    assert Repo.get!(Ixway.Gateway.Key, key.id).status == "revoked"
  end

  test "hard identity revocation also burns its owner grant", f do
    assert {:ok, _} = publish(f, 3, 1, [f.first_grant])
    [first | _] = f.bindings

    request = %{
      "operation_id" => Ecto.UUID.generate(),
      "directory_id" => first["directory_id"],
      "expected_revision" => 1
    }

    assert {:ok, _} =
             Management.Directory.revoke(
               directory_assertion(f.source, "directory.revoke", request),
               request
             )

    assert [[true]] =
             Repo.query!(
               "SELECT revoked FROM managed_owner_grants WHERE grant_id=$1::text::uuid",
               [f.first_grant["grant_id"]]
             ).rows
  end

  test "database constraints prevent grant rebinding and tombstone resurrection", f do
    assert {:ok, _} = publish(f, 3, 1, [f.first_grant])
    assert {:ok, _} = publish(f, 4, 2, [])

    for sql <- [
          "UPDATE managed_owner_grants SET revoked=false",
          "UPDATE managed_owner_grants SET membership_generation=2",
          "DELETE FROM managed_owner_grants"
        ] do
      assert_raise Postgrex.Error, fn -> Repo.query!(sql, [], mode: :savepoint) end
    end
  end

  test "local suspension is never cleared or acknowledged as an effective promotion", f do
    f.successor |> Ecto.Changeset.change(status: "suspended") |> Repo.update!()
    assert {:ok, result} = publish(f, 3, 1, [f.first_grant, f.second_grant])
    assert result["ownership"]["effective_grants"] == [f.first_grant]
    assert %{role: "member", status: "suspended"} = Accounts.get_user!(f.successor.id)
  end

  test "ownership revision and protocol omission cannot bypass a newer decision", f do
    assert {:ok, _} = publish(f, 3, 2, [f.first_grant])

    assert {:error, :ownership_revision_conflict} =
             publish(f, 4, 1, [f.first_grant, f.second_grant])

    assert {:error, :ownership_revision_conflict} =
             publish(f, 4, 2, [f.first_grant, f.second_grant])

    legacy = payload_fixture(f.source, f.bindings, %{"revision" => 4})

    assert {:error, :ownership_contract_required} =
             Authority.publish(signed(f.source, legacy), legacy)

    assert Accounts.get_user!(f.successor.id).role == "member"
  end

  test "a failed challenge rolls back ownership changes along with the authority watermark", f do
    assert {:error, :fresh_challenge_required} =
             publish(f, 3, 1, [f.second_grant], %{
               "challenge" => Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
             })

    assert Accounts.get_user!(f.owner.id).role == "owner"
    assert Accounts.get_user!(f.successor.id).role == "member"
    assert {:ok, _} = publish(f, 3, 1, [f.first_grant])
  end

  test "invalid or rebound grants cannot change authority", f do
    for invalid <- [
          %{},
          %{"revision" => 0, "grants" => []},
          %{"revision" => 1, "grants" => [nil]},
          %{"revision" => 1, "grants" => [f.first_grant, f.first_grant]},
          %{"revision" => 1, "grants" => [Map.put(f.first_grant, "role", "owner")]}
        ] do
      payload = payload_fixture(f.source, f.bindings, %{"revision" => 3, "ownership" => invalid})
      assert {:error, :invalid_input} = Authority.publish(signed(f.source, payload), payload)
    end

    assert {:ok, _} = publish(f, 3, 1, [f.first_grant])
    rebound = %{f.second_grant | "grant_id" => f.first_grant["grant_id"]}
    assert {:error, :ownership_grant_conflict} = publish(f, 4, 2, [rebound])
    assert Accounts.get_user!(f.owner.id).role == "owner"
    assert Accounts.get_user!(f.successor.id).role == "member"
  end

  test "security denial may leave no effective owner and quarantine the installation", f do
    assert {:ok, _} = publish(f, 3, 1, [f.first_grant])
    denied = Enum.map(f.bindings, &(principal(&1) |> Map.put("eligible", false)))
    assert {:ok, result} = publish(f, 4, 1, [f.first_grant], %{"principals" => denied})
    assert result["ownership"]["effective_grants"] == []
    assert Accounts.get_user!(f.owner.id).role == "member"
    refute ManagedAuthority.user?(f.owner.id)
    refute ManagedAuthority.inference_ready() == :ok
  end

  defp grant(binding),
    do: %{
      "grant_id" => Ecto.UUID.generate(),
      "directory_id" => binding["directory_id"],
      "membership_generation" => 1
    }

  defp publish(f, revision, ownership_revision, grants, overrides \\ %{}) do
    ownership = %{
      "revision" => ownership_revision,
      "grants" => Enum.sort_by(grants, & &1["directory_id"])
    }

    payload =
      payload_fixture(
        f.source,
        f.bindings,
        Map.merge(%{"revision" => revision, "ownership" => ownership}, overrides)
      )

    schema =
      Contract.schema("authority_request") |> JSV.build!()

    assert {:ok, _} = JSV.validate(payload, schema)

    case Authority.publish(signed(f.source, payload), payload) do
      {:ok, result} = ok ->
        schema =
          Contract.schema("authority_result") |> JSV.build!()

        assert {:ok, _} = JSV.validate(result, schema)
        ok

      error ->
        error
    end
  end
end
