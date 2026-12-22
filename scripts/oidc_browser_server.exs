# Disposable browser fixture in a unique database owned by the Chrome driver.
alias Ixway.{Accounts, Installation, Operator, Repo}
alias Ixway.Accounts.{ExternalIdentity, OIDC, User}
alias IxwayWeb.Endpoint

unless Mix.env() == :test and System.fetch_env!("MIX_TEST_DATABASE_PREFIX") != "",
  do: raise("Use an owned test database")

Logger.configure(level: :warning)
port = String.to_integer(System.fetch_env!("PORT"))
origin = "http://localhost:#{port}"
issuer = System.fetch_env!("BROWSER_ISSUER")
email = System.fetch_env!("BROWSER_FIXTURE_EMAIL")
password = System.fetch_env!("BROWSER_FIXTURE_PASSWORD")
file = System.fetch_env!("BROWSER_FIXTURE_FILE")

for {name, value} <- %{
      "ORIGIN" => origin,
      "ISSUER" => issuer,
      "CLIENT_ID" => "ixway-browser",
      "CLIENT_SECRET" => System.fetch_env!("BROWSER_CLIENT_SECRET"),
      "LOCAL_HTTP" => "true",
      "MFA_ACRS" => "urn:fixture:mfa",
      "STANDALONE_ENROLLMENT" => "true"
    } do
  System.put_env("IXWAY_OIDC_" <> name, value)
end

runtime = Config.Reader.read!("priv/runtime.exs", env: :dev)
Application.put_env(:ixway, OIDC, runtime[:ixway][OIDC])
Application.put_env(:ueberauth_oidcc, :providers, runtime[:ueberauth_oidcc][:providers])

Application.put_env(
  :ixway,
  Endpoint,
  Keyword.merge(Application.fetch_env!(:ixway, Endpoint),
    server: true,
    http: [ip: {127, 0, 0, 1}, port: port],
    url: [scheme: "http", host: "localhost", port: port]
  )
)

config = Application.fetch_env!(:ixway, Repo) |> Keyword.put(:pool, DBConnection.ConnectionPool)
true = Regex.match?(~r/^ixway_oidc_browser_[0-9a-f]{16}$/, config[:database])
Application.put_env(:ixway, Repo, config)
:ok = Ixway.Release.migrate()
{:ok, _} = Application.ensure_all_started(:ixway)
{:ok, _} = Installation.ensure(mode: :standalone)
false = Repo.exists?(User)
File.write!(file, Jason.encode!(%{email: email}))
# Consume only named fixture operations from the Chrome driver's private directory.
Stream.repeatedly(fn -> Process.sleep(50) end)
|> Enum.each(fn _ ->
  if File.exists?(file <> ".command") do
    op = File.read!(file <> ".command")
    File.rm!(file <> ".command")

    case op do
      "local" ->
        for status <- ["pending", "suspended"] do
          %User{}
          |> User.email_changeset(%{email: status <> "@example.invalid"})
          |> Ecto.Changeset.change(status: status)
          |> Repo.insert!()
        end

        %User{}
        |> User.email_changeset(%{email: email})
        |> User.password_changeset(%{password: password})
        |> Ecto.Changeset.change(
          role: "owner",
          status: "active",
          confirmed_at: DateTime.utc_now(:second)
        )
        |> Repo.insert!()

      "join" ->
        user =
          %User{}
          |> User.email_changeset(%{email: "recovery@example.invalid"})
          |> User.password_changeset(%{password: password})
          |> Ecto.Changeset.change(
            role: "owner",
            status: "active",
            confirmed_at: DateTime.utc_now(:second)
          )
          |> Repo.insert!()

        secret = Base.decode64!(System.fetch_env!("BROWSER_RECOVERY_SECRET"))

        user
        |> Ecto.Changeset.change(totp_secret: Accounts.MFA.encrypt(secret, user.id))
        |> Repo.update!()

      "enforce" ->
        %{id: id} = Accounts.get_user_by_email("recovery@example.invalid")
        {:ok, %{"mode" => "required"}} = Ixway.Release.require_company_signin("company", id, 0)

      "refresh-discovery" ->
        # A refresh that fails during the outage must leave the node serving.
        :ok = Oidcc.ProviderConfiguration.Worker.refresh_configuration(:ixway_oidc)
        true = Process.alive?(Process.whereis(:ixway_oidc))

      "member" ->
        user =
          %User{} |> User.external_changeset("member@example.invalid", "member") |> Repo.insert!()

        Repo.insert!(%ExternalIdentity{
          user_id: user.id,
          directory_id: "standalone-member:" <> user.id,
          issuer: issuer,
          client_id: "ixway-browser",
          subject: "member"
        })

      "local-intact" ->
        %User{identity_source: "local", hashed_password: hash} = Accounts.get_user_by_email(email)
        true = is_binary(hash)

      "saved-" <> value ->
        %{value: %{"value" => minutes}} =
          Repo.get!(Operator.Setting, "security.browser_session_idle_minutes")

        ^value = Integer.to_string(minutes)
    end

    File.write!(file <> ".done", op)
  end
end)
