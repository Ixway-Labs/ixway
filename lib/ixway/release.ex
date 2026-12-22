defmodule Ixway.Release do
  @moduledoc """
  Migration and deployment maintenance from an assembled OTP release.

  Run `migrate/0` and managed `initialize_installation/0` with `bin/ixway eval`
  before starting the server. The account, encryption and automation helpers
  use `bin/ixway rpc` against the running release, so they use its
  configured repository, keyring and publication processes without starting a
  second endpoint or job consumer. These functions require trusted deployment
  shell access; they are not customer administration endpoints.

  Account results omit password hashes, authentication tokens and encrypted
  factors. Automation provisioning returns its new bearer once; protect that
  command's output as a secret. Encryption operations return only inventory
  counts or sanitized failure metadata.
  """

  alias Ixway.Accounts.Admission
  alias Ixway.Mailer.OperatorMailbox
  alias Ixway.Security.Rotation

  @app :ixway

  @doc "Applies pending migrations to the repositories configured for the assembled release."
  @spec migrate() :: :ok
  def migrate do
    load_app()

    for repo <- Application.fetch_env!(@app, :ecto_repos) do
      {:ok, _started_repo, _migrations} =
        Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end

    :ok
  end

  @doc "Initializes a fresh migrated database from /run/secrets/ixway-installation.json; never logs its token."
  @spec initialize_installation() :: {:ok, map()} | {:error, atom()}
  def initialize_installation do
    load_app()

    with {:ok, bytes} <- File.read("/run/secrets/ixway-installation.json"),
         {:ok, %{"installation_id" => id, "bootstrap_token" => token}} <- Jason.decode(bytes),
         {:ok, result, _} <-
           Ecto.Migrator.with_repo(Ixway.Repo, fn _ ->
             Ixway.Installation.initialize(id, token)
           end) do
      result
    else
      _ -> {:error, :invalid_initialization_file}
    end
  end

  @doc "Installs the initial owner once; public registration cannot bootstrap."
  @spec bootstrap_owner(email :: String.t()) :: {:ok, map()} | {:error, atom()}
  def bootstrap_owner(email) do
    case Ixway.Access.bootstrap_owner(email) do
      {:ok, user} -> {:ok, account_result(user)}
      {:error, %Ecto.Changeset{}} -> {:error, :invalid_input}
      {:error, _} = error -> error
    end
  end

  @doc "Takes the latest local account mail for this address on the serving node."
  @spec take_local_mail(address :: String.t()) :: {:ok, String.t()} | {:error, atom()}
  def take_local_mail(address), do: OperatorMailbox.take(address)

  @doc "Restores owner access with an audit reason; optionally resets a lost factor."
  @spec recover_owner(email :: String.t(), reason :: String.t(), opts :: keyword()) ::
          {:ok, map()} | {:error, atom()}
  def recover_owner(email, reason, opts \\ []) do
    Ixway.Commands.run(
      Ixway.Access.deployment_operator(),
      fn _ -> true end,
      fn ->
        with {:ok, user} <- Ixway.Access.recover_owner(email, reason),
             {:ok, user} <- recover_factor(user, reason, opts) do
          {:ok, account_result(user)}
        else
          {:error, error} -> Ixway.Repo.rollback(error)
        end
      end,
      fn -> {:error, :recovery_refused} end,
      %{action: :release_owner_recovery}
    )
  end

  @doc "Recovers the authenticator of an existing active local account while preserving its role and grants."
  @spec reset_account_authenticator(email :: String.t(), reason :: String.t()) ::
          {:ok, map()} | {:error, atom()}
  def reset_account_authenticator(email, reason) when is_binary(email) do
    with {:ok, user} <- Admission.reset_mfa(email, reason, :enrolled_member),
         do: {:ok, account_result(user)}
  end

  def reset_account_authenticator(_, _), do: {:error, :invalid_input}

  @doc "Reads the current revision and status of a standalone organization sign-in."
  defdelegate standalone_signin_status(user_id),
    to: Ixway.Accounts.StandaloneEnrollment,
    as: :status

  @doc "Returns credential-free OIDC setup facts from the serving node's discovery cache."
  @spec standalone_signin_check() :: map()
  def standalone_signin_check do
    alias Ixway.Accounts.{IdentityPolicy, OIDC, StandaloneEnrollment}
    origin = OIDC.config()[:origin]
    policy = IdentityPolicy.standalone_policy()

    %{
      configured: OIDC.enabled?(),
      browser_origin: origin,
      callbacks:
        for(
          provider <- ~w(oidc oidc_step_up),
          is_binary(origin),
          do: origin <> "/auth/#{provider}/callback"
        ),
      discovery_ready: OIDC.provider_ready?(),
      exercised: OIDC.Provider.observations(),
      mfa_classes: OIDC.config()[:mfa_acrs] || [],
      enrollment_available: StandaloneEnrollment.enabled?(),
      policy: Map.take(policy, ~w(mode scope)),
      recovery_owner: IdentityPolicy.recovery_readiness()
    }
  end

  @doc "Reads the current broker policy revision for a deployment-shell change."
  defdelegate standalone_signin_policy(),
    to: Ixway.Accounts.IdentityPolicy,
    as: :standalone_policy

  @doc "Preauthorizes an exact broker subject as a new standalone member under the current company policy."
  defdelegate admit_company_member(attrs),
    to: Ixway.Accounts.StandaloneEnrollment,
    as: :admit_member

  @doc "Closes interactive local sign-in except for a proven password-and-TOTP recovery owner."
  defdelegate require_company_signin(connection, recovery_owner_id, expected_revision),
    to: Ixway.Accounts.IdentityPolicy,
    as: :require_company

  @doc "Requires a proven broker connection or restores optional external sign-in."
  defdelegate configure_standalone_signin(mode, connection, expected_revision),
    to: Ixway.Accounts.IdentityPolicy,
    as: :configure_standalone

  @doc "Permanently revokes a standalone organization sign-in at the displayed account revision."
  defdelegate revoke_standalone_signin(user_id, expected_version),
    to: Ixway.Accounts.StandaloneEnrollment,
    as: :revoke

  @doc "Counts live encrypted rows by store, field and key ID, without values."
  @spec encryption_inventory() :: [
          %{store: String.t(), field: String.t(), key_id: String.t(), count: pos_integer()}
        ]
  def encryption_inventory, do: Rotation.inventory()

  @doc "Re-encrypts live stores in resumable batches with the configured current key."
  @spec rotate_encryption() ::
          {:ok, non_neg_integer()}
          | {:error,
             :encryption_key_unavailable
             | %{store: String.t(), field: String.t(), reason: :invalid_ciphertext}}
  def rotate_encryption, do: Rotation.rotate()

  @doc "Creates named, scoped automation; the returned bearer is shown only once."
  @spec provision_automation(
          name :: String.t(),
          actions :: [atom() | String.t()],
          project_ids :: [Ecto.UUID.t()],
          expires_at :: String.t(),
          opts :: keyword()
        ) :: {:ok, map(), String.t()} | {:error, term()}
  def provision_automation(name, actions, project_ids, expires_at, opts \\ []) do
    with {:ok, expiry, 0} <- DateTime.from_iso8601(expires_at),
         {:ok, identity, token} <-
           Ixway.Automation.provision(name, actions, project_ids, expiry, opts) do
      {:ok, automation_result(identity), token}
    else
      {:ok, _, _} -> {:error, :invalid_expiry}
      {:error, %Ecto.Changeset{}} -> {:error, :invalid_input}
      {:error, _} = error -> error
    end
  end

  @doc "Revokes named automation after checking the displayed revision."
  @spec revoke_automation(id :: Ecto.UUID.t(), revision :: integer()) ::
          {:ok, map()} | {:error, term()}
  def revoke_automation(id, revision) do
    with {:ok, identity} <- Ixway.Automation.revoke(id, revision),
         do: {:ok, automation_result(identity)}
  end

  defp recover_factor(user, reason, opts) do
    if Keyword.get(opts, :reset_mfa, false),
      do: Admission.reset_mfa(user.email, reason),
      else: {:ok, user}
  end

  defp account_result(user),
    do: Map.take(user, [:id, :email, :role, :status, :access_version])

  defp automation_result(identity),
    do:
      Map.take(identity, [
        :id,
        :name,
        :actions,
        :project_ids,
        :global,
        :expires_at,
        :status,
        :revision
      ])

  defp load_app, do: Application.load(@app)
end
