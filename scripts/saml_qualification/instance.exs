# This fixture has no public routes beyond the normal standalone application.
# The outer command owns the entire database server, including its restore target.
alias Ixway.{Access, Accounts, Installation, Release, Repo}
alias Ixway.Accounts.{MFA, User}
alias IxwayWeb.Endpoint

unless Mix.env() == :test, do: raise("SAML qualification needs MIX_ENV=test")
[file, database] = System.argv()

unless database in ["ixway_saml", "ixway_restored"],
  do: raise("Unexpected qualification database")

settings = file |> File.read!() |> Jason.decode!()
Logger.configure(level: :error)

# Test startup deliberately clears IXWAY_* from the developer shell. Evaluate
# the same deployment OIDC config with these newly generated values and take
# only the two public OIDC provider settings.
for {name, value} <- %{
      "ISSUER" => settings["issuer"],
      "CLIENT_ID" => "ixway",
      "CLIENT_SECRET" => settings["client_secret"],
      "ORIGIN" => settings["app"],
      "MFA_ACRS" => "2",
      "LOCAL_HTTP" => "true",
      "STANDALONE_ENROLLMENT" => "true",
      "CONNECTION_PARAMETER" => "kc_idp_hint"
    },
    do: System.put_env("IXWAY_OIDC_" <> name, value)

runtime = Config.Reader.read!("priv/runtime.exs", env: :dev)
Application.put_env(:ixway, Accounts.OIDC, runtime[:ixway][Accounts.OIDC])
Application.put_env(:ueberauth_oidcc, :providers, runtime[:ueberauth_oidcc][:providers])

Application.put_env(:ixway, Repo,
  hostname: "127.0.0.1",
  username: "postgres",
  password: settings["database_password"],
  port: settings["postgres_port"],
  database: database,
  pool_size: 8,
  log: false
)

port = URI.parse(settings["app"]).port

Application.put_env(
  :ixway,
  Endpoint,
  Keyword.merge(Application.fetch_env!(:ixway, Endpoint),
    server: true,
    http: [ip: {127, 0, 0, 1}, port: port],
    url: [host: "127.0.0.1", port: port]
  )
)

IO.puts("SAML_MIGRATING")
if database == "ixway_saml", do: Release.migrate()
IO.puts("SAML_BOOTING")
{:ok, _} = Application.ensure_all_started(:ixway)
{:ok, %{mode: "standalone"}} = Installation.ensure(mode: :standalone)

IO.puts("SAML_SEEDING")
if database == "ixway_saml" do
  for name <- ["owner", "recovery", "returning"] do
    # Model a populated installation. Fixture setup issues no browser session
    # or MFA proof; all subsequent logins use the normal HTTP endpoints.
    owner =
      %User{}
      |> User.email_changeset(%{email: name <> "@example.invalid"})
      |> Ecto.Changeset.change(
        role: if(name == "returning", do: "member", else: "owner"),
        status: if(name == "returning", do: "suspended", else: "active"),
        confirmed_at: DateTime.utc_now(:second)
      )
      |> Repo.insert!()

    secret = Base.decode16!(settings[name <> "_otp"], case: :mixed)

    owner
    |> User.password_changeset(%{password: settings[name <> "_password"]})
    |> Ecto.Changeset.change(totp_secret: MFA.encrypt(secret, owner.id))
    |> Repo.update!()
  end
end

IO.puts("SAML_READY")

for line <- IO.stream(:stdio, :line) do
  case String.trim(line) do
    "enforce" ->
      owner = Accounts.get_user_by_email("recovery@example.invalid")
      {:ok, %{"revision" => 1}} = Release.require_company_signin("company", owner.id, 0)

    "bound" ->
      %User{
        role: "owner",
        status: "active",
        identity_source: "external",
        hashed_password: nil,
        id: id
      } =
        Accounts.get_user_by_email("owner@example.invalid")

      {:ok, %{binding_status: "active"}} = Release.standalone_signin_status(id)

    "required" ->
      %{id: id} = Accounts.get_user_by_email("recovery@example.invalid")
      %{"revision" => 1, "scope" => "installation", "recovery_owner_id" => ^id, "connection" => "company"} =
        Release.standalone_signin_policy()

    "admit-member" ->
      {:ok, %{user_id: id}} = Release.admit_company_member(%{
        account_id: settings["member_id"], issuer: settings["issuer"], client_id: "ixway",
        subject: settings["member_subject"], email: "colleague@example.invalid", policy_revision: 1
      })
      %User{role: "member", status: "active", identity_source: "external", id: ^id} = Accounts.get_user_by_email("colleague@example.invalid")

    "member-signed-in" ->
      %{rows: [[1]]} = Repo.query!("""
      SELECT count(*) FROM users_tokens t JOIN users u ON u.id=t.user_id
      WHERE t.context='session' AND t.authenticated_method='oidc' AND u.role='member'
        AND t.identity_evidence->>'identity_provider'='company' AND u.id=$1::text::uuid
      """, [settings["member_id"]])

    "reactivate-local" ->
      local = Accounts.get_user_by_email("returning@example.invalid")
      {:ok, %{status: "active"}} = Access.update_user(Access.deployment_operator(), local.id,
        %{status: "active"}, local.access_version)
      {:error, :recovery_refused} = Release.recover_owner(local.email, "Local account remains closed")

    "protect-recovery" ->
      owner = Accounts.get_user_by_email("recovery@example.invalid")
      {:error, :protected_recovery_owner} = Access.update_user(Access.deployment_operator(), owner.id,
        %{status: "suspended"}, owner.access_version)

    "suspend-recovery" ->
      owner = Accounts.get_user_by_email("recovery@example.invalid")

      {:ok, %{status: "suspended"}} =
        Access.update_user(
          Access.deployment_operator(),
          owner.id,
          %{status: "suspended"},
          owner.access_version
        )

    "recover-owner" ->
      %{id: id, status: "suspended", identity_source: "local"} =
        Accounts.get_user_by_email("recovery@example.invalid")

      {:ok, %{id: ^id, status: "active", role: "owner"}} =
        Release.recover_owner(
          "recovery@example.invalid",
          "Restore rehearsal during company IdP outage"
        )

      %{rows: [[1]]} =
        Repo.query!("SELECT count(*) FROM account_access_audits WHERE action='owner.recover'")

    "rollback" ->
      {:ok, %{"revision" => 2, "mode" => "optional"}} =
        Release.configure_standalone_signin(:optional, nil, 1)

    "one-session" ->
      %{rows: [[1]]} =
        Repo.query!(
          "SELECT count(*) FROM users_tokens WHERE authenticated_method='oidc' AND context='session'"
        )

    "no-sessions" ->
      %{rows: [[0]]} =
        Repo.query!("SELECT count(*) FROM users_tokens WHERE context='session'")
  end

  IO.puts("SAML_OK")
end
