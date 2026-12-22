defmodule Ixway.Accounts.IdentityPolicyTest do
  use Ixway.DataCase, async: false
  import Ixway.OIDCFixtures
  alias Ixway.{Accounts, Management}
  alias Ixway.Accounts.{IdentityPolicy, OIDC, UserToken}

  setup do
    {fixture, user, binding} = external_user_fixture()
    %{fixture: fixture, user: user, binding: binding}
  end

  test "default policy retains existing OIDC behavior and records returned provenance", %{
    binding: binding
  } do
    {token, user} = external_session_fixture(binding, %{"identity_provider" => "connection-a"})
    assert user.auth_evidence["identity_provider"] == "connection-a"
    assert user.auth_evidence["identity_policy_revision"] == 0
    assert IdentityPolicy.session_allowed?(user.auth_evidence)
    rotated = Accounts.generate_user_session_token(user)

    assert Repo.get_by!(UserToken, token: rotated).identity_evidence ==
             Repo.get_by!(UserToken, token: token).identity_evidence

    for value <- ["", "a/b", "<script>", String.duplicate("a", 161), 1, ["connection-a"]] do
      claims = auth_fixture(binding, %{"identity_provider" => value}).extra.raw_info.claims
      assert {:error, :invalid_identity} = OIDC.evidence(claims)
    end
  end

  test "requiring a connection invalidates sessions, proofs and pending callbacks", context do
    {session, _} = external_session_fixture(context.binding)
    proof = proof_fixture(context.binding)
    {:ok, attempt} = OIDC.begin_login("oidc")
    :ok = OIDC.consume_login(attempt, "oidc")

    assert {:ok, %{"revision" => 1, "mode" => "required"}} =
             configure(context.fixture, 0, "required", "company-a")

    refute Accounts.get_user_by_session_token(session)
    refute Accounts.generate_user_session_token(proof)

    assert {:error, :invalid_identity} =
             OIDC.finish_login(
               attempt,
               auth_fixture(context.binding, %{"identity_provider" => "company-a"})
             )

    assert Accounts.get_user!(context.user.id).role == "owner"
  end

  test "missing, other-connection and old authentication cannot satisfy required SSO", context do
    assert {:ok, _} = configure(context.fixture, 0, "required", "company-a")
    minimum = IdentityPolicy.current()["minimum_auth_time"]

    for claims <- [
          %{},
          %{"identity_provider" => "company-b"},
          %{"identity_provider" => "google"},
          %{"identity_provider" => "company-a", "auth_time" => minimum - 1}
        ] do
      {:ok, attempt} = OIDC.begin_login("oidc")
      :ok = OIDC.consume_login(attempt, "oidc")

      assert {:error, :invalid_identity} =
               OIDC.finish_login(attempt, auth_fixture(context.binding, claims))
    end

    {_, user} = external_session_fixture(context.binding, %{"identity_provider" => "company-a"})
    assert user.id == context.user.id
    assert user.auth_evidence["identity_policy_revision"] == 1
  end

  test "required sign-in rejects cached provider authentication above the policy floor",
       context do
    assert {:ok, _} = configure(context.fixture, 0, "required", "company-a")
    cached = System.system_time(:second) - 120

    Repo.query!("UPDATE oidc_identity_policy SET minimum_auth_time=$1 WHERE singleton", [
      cached - 1
    ])

    claims = %{"identity_provider" => "company-a", "auth_time" => cached, "acr" => nil}
    {:ok, attempt} = OIDC.begin_login("oidc")
    :ok = OIDC.consume_login(attempt, "oidc")

    assert {:error, :invalid_identity} =
             OIDC.finish_login(attempt, auth_fixture(context.binding, claims))

    fresh_claims = Map.delete(claims, "auth_time")
    {token, user} = external_session_fixture(context.binding, fresh_claims)
    stored = Repo.get_by!(UserToken, token: token)

    stored
    |> Ecto.Changeset.change(
      authenticated_at: DateTime.from_unix!(cached),
      identity_evidence: Map.put(user.auth_evidence, "auth_time", cached)
    )
    |> Repo.update!()

    assert {current, _} = Accounts.get_user_by_session_token(token)
    assert is_binary(Accounts.generate_user_session_token(current, reissue: true))

    assert {:ok, _} = configure(context.fixture, 1, "optional", nil)

    assert {_, %{auth_evidence: %{"auth_time" => ^cached}}} =
             external_session_fixture(context.binding, claims)
  end

  test "SQL session lookup rejects stale policy evidence independently of deletion", context do
    {session, _} =
      external_session_fixture(context.binding, %{"identity_provider" => "company-a"})

    stored = Repo.get_by!(UserToken, token: session)
    assert {:ok, _} = configure(context.fixture, 0, "required", "company-a")
    # Simulate a stale writer restoring old persisted material after invalidation.
    Repo.insert!(stored)
    refute Accounts.get_user_by_session_token(session)
    refute IdentityPolicy.session_allowed?(stored.identity_evidence)
  end

  test "policy replay is idempotent and altered payloads or stale revisions fail", context do
    payload = payload(0, "required", "company-a")
    token = directory_assertion(context.fixture, "directory.policy", payload)
    assert {:ok, result} = IdentityPolicy.configure(token, payload)
    assert {:ok, ^result} = IdentityPolicy.configure(token, payload)
    assert {:error, :revision_conflict} = configure(context.fixture, 0, "optional", nil)
    changed = Map.put(payload, "connection", "company-b")

    assert {:error, :idempotency_conflict} =
             IdentityPolicy.configure(
               directory_assertion(context.fixture, "directory.policy", changed),
               changed
             )

    assert IdentityPolicy.current()["connection"] == "company-a"
  end

  test "policy writes need the installation's signed directory authority", context do
    payload = payload(0, "required", "company-a")

    assert {:error, :unauthenticated} =
             IdentityPolicy.configure("not-a-service-assertion", payload)

    token = directory_assertion(context.fixture, "directory.bind", payload)
    assert {:error, _} = IdentityPolicy.configure(token, payload)
    assert IdentityPolicy.current()["revision"] == 0
  end

  test "optional transition still invalidates the old policy but permits ordinary login",
       context do
    assert {:ok, _} = configure(context.fixture, 0, "required", "company-a")
    {old, _} = external_session_fixture(context.binding, %{"identity_provider" => "company-a"})
    assert {:ok, _} = configure(context.fixture, 1, "optional", nil)
    refute Accounts.get_user_by_session_token(old)
    {_, user} = external_session_fixture(context.binding)
    assert user.id == context.user.id
    assert user.auth_evidence["identity_policy_revision"] == 2
  end

  test "a database clock ahead of the fixtures cannot strand a fresh login behind the floor",
       context do
    database_clock_ahead()
    assert {:ok, _} = configure(context.fixture, 0, "required", "company-a")
    minimum = IdentityPolicy.current()["minimum_auth_time"]
    assert minimum <= System.system_time(:second)
    {_, user} = external_session_fixture(context.binding, %{"identity_provider" => "company-a"})
    assert user.auth_evidence["identity_policy_revision"] == 1
    {:ok, attempt} = OIDC.begin_login("oidc")
    :ok = OIDC.consume_login(attempt, "oidc")
    earlier = %{"identity_provider" => "company-a", "auth_time" => minimum - 1}

    assert {:error, :invalid_identity} =
             OIDC.finish_login(attempt, auth_fixture(context.binding, earlier))
  end

  test "invalid policy values cannot weaken the existing policy", context do
    for {mode, connection} <- [
          {"required", nil},
          {"required", "bad/provider"},
          {"optional", ""},
          {"disabled", nil},
          {"optional", %{}}
        ] do
      assert {:error, :invalid_input} = configure(context.fixture, 0, mode, connection)
    end

    assert IdentityPolicy.current()["revision"] == 0
  end

  test "navigation uses only the configured hint name and the stored connection", context do
    Application.put_env(:ixway, OIDC, Keyword.put(OIDC.config(), :connection_parameter, "idp"))
    assert IdentityPolicy.authorization_params() == %{"max_age" => "7200"}

    assert IdentityPolicy.authorization_params(:step_up) == %{
             "max_age" => "60",
             "prompt" => "login",
             "acr_values" => "urn:fixture:mfa"
           }

    assert {:ok, _} = configure(context.fixture, 0, "required", "company-a")

    assert IdentityPolicy.authorization_params() == %{
             "idp" => "company-a",
             "max_age" => "60",
             "prompt" => "login"
           }

    assert IdentityPolicy.authorization_params(:step_up) == %{
             "idp" => "company-a",
             "max_age" => "60",
             "prompt" => "login",
             "acr_values" => "urn:fixture:mfa"
           }

    Application.put_env(
      :ixway,
      OIDC,
      Keyword.put(OIDC.config(), :connection_parameter, "redirect_uri")
    )

    assert IdentityPolicy.authorization_params() == %{"max_age" => "60", "prompt" => "login"}
  end

  test "discovery advertises the implemented versioned policy capability", context do
    token = Ixway.ManagementFixtures.assertion(context.fixture)
    assert {:ok, %{"capabilities" => capabilities}} = Management.discover(token)
    assert capabilities["federated_session_policy"] == 1
  end

  defp configure(fixture, revision, mode, connection) do
    payload = payload(revision, mode, connection)

    on_fixture_clock(fn ->
      IdentityPolicy.configure(directory_assertion(fixture, "directory.policy", payload), payload)
    end)
  end

  # Lets this transaction's `clock_timestamp()` run ahead, as a VM database's can.
  defp database_clock_ahead do
    Repo.query!("CREATE SCHEMA fixture_clock")

    Repo.query!("""
    CREATE FUNCTION fixture_clock.clock_timestamp() RETURNS timestamptz LANGUAGE sql
      AS $$ SELECT pg_catalog.clock_timestamp() + interval '1 second' $$
    """)

    Repo.query!(~s|SET LOCAL search_path TO fixture_clock, pg_catalog, "$user", public|)
  end

  defp payload(revision, mode, connection),
    do: %{
      "operation_id" => Ecto.UUID.generate(),
      "expected_revision" => revision,
      "mode" => mode,
      "connection" => connection
    }
end
