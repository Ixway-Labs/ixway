defmodule Ixway.OIDCFixtures do
  @moduledoc false
  alias Ixway.{Accounts, Management}
  alias Ixway.Accounts.OIDC
  alias Ixway.Management.Canonical

  def oidc_config_fixture do
    old = Application.get_env(:ixway, OIDC)
    ExUnit.Callbacks.on_exit(fn -> Application.put_env(:ixway, OIDC, old) end)

    Application.put_env(:ixway, OIDC,
      enabled: true,
      issuer: "https://identity.example.invalid",
      client_id: "installation-a",
      mfa_acrs: ["urn:fixture:mfa"]
    )
  end

  def external_user_fixture do
    oidc_config_fixture()
    f = Ixway.ManagementFixtures.bound_fixture()
    payload = Map.put(binding_payload(), "initial_owner", true)

    {:ok, result} =
      Management.Directory.bind(directory_assertion(f, "directory.bind", payload), payload)

    Ixway.AuthorityFixtures.publish_fixture(f, [payload])
    {f, Accounts.get_user!(result["user_id"]), payload}
  end

  def binding_payload,
    do: %{
      "operation_id" => Ecto.UUID.generate(),
      "directory_id" => Ecto.UUID.generate(),
      "issuer" => OIDC.config()[:issuer],
      "client_id" => OIDC.config()[:client_id],
      "subject" => Ecto.UUID.generate(),
      "email" => Ixway.AccountsFixtures.unique_user_email(),
      "expected_revision" => 0,
      "initial_owner" => false
    }

  def directory_assertion(f, kind, payload) do
    Ixway.ManagementFixtures.assertion(f, %{
      "scope" => ["directory:write"],
      "operation" => kind,
      "jti" => payload["operation_id"],
      "request_sha256" => Base.encode16(Canonical.digest(payload), case: :lower)
    })
  end

  def auth_fixture(binding, overrides \\ %{}) do
    now = System.system_time(:second)

    claims =
      Map.merge(
        %{
          "iss" => binding["issuer"],
          "sub" => binding["subject"],
          "aud" => binding["client_id"],
          "iat" => now,
          "exp" => now + 300,
          "auth_time" => now,
          "acr" => "urn:fixture:mfa",
          "amr" => ["pwd", "otp"]
        },
        overrides
      )

    %Ueberauth.Auth{
      provider: :oidc,
      strategy: Ueberauth.Strategy.Oidcc,
      extra: %Ueberauth.Auth.Extra{raw_info: %UeberauthOidcc.RawInfo{claims: claims}}
    }
  end

  @doc """
  Runs a policy change and keeps its authentication floor on this VM's clock.

  The policy stamps `minimum_auth_time` with the database clock, while
  `auth_fixture/2` and `OIDC.evidence/2` read this VM's clock. A database on
  another clock, such as Postgres in a local container VM a few milliseconds
  ahead, can record the next second for a change made just before a boundary.
  A login stamped right after the change is then older than the floor, yet no
  later stamp can be newer than this clock. Lowering the floor to the second read
  before the change keeps it at or before the change on both clocks and leaves
  earlier authentication below it.
  """
  def on_fixture_clock(change) when is_function(change, 0) do
    before = System.system_time(:second)
    result = change.()

    if match?({:ok, _}, result) do
      Ixway.Repo.query!(
        "UPDATE oidc_identity_policy SET minimum_auth_time=LEAST(minimum_auth_time,$1) WHERE singleton",
        [before]
      )
    end

    result
  end

  def proof_fixture(binding, overrides \\ %{}) do
    {:ok, attempt} = OIDC.begin_login("oidc")
    :ok = OIDC.consume_login(attempt, "oidc")
    {:ok, user} = OIDC.finish_login(attempt, auth_fixture(binding, overrides))
    user
  end

  def external_session_fixture(binding, overrides \\ %{}) do
    token = binding |> proof_fixture(overrides) |> Accounts.generate_user_session_token()
    {user, _} = Accounts.get_user_by_session_token(token)
    {token, user}
  end
end
