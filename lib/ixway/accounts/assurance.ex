defmodule Ixway.Accounts.Assurance do
  @moduledoc """
  Authentication assurance policy for a current account scope.

  The caller supplies the build environment as a compiled literal, never from
  a request, application runtime setting or environment variable. Development
  owners may use recent primary authentication when enrollment is optional.
  Enrolled local accounts require recent password authentication plus TOTP.
  An organization can require enrollment for owners, operators and security
  administrators, or for every role. Either requirement applies in every build.

  This predicate does not grant roles or load authority. Context gates must
  refresh the account and persisted session before applying it.

  """

  alias Ixway.Accounts.{OIDC, Scope, User, UserToken}
  alias Ixway.Operator.Settings

  @all_mfa "security.require_mfa_for_all_roles"
  @authority_mfa "security.require_mfa_for_authority_roles"
  @authority_roles ~w(owner operator security_admin)

  @typedoc "Second-factor requirements for privileged roles and for all accounts."
  @type policy :: %{authority_mfa: boolean(), all_mfa: boolean()}

  @doc "Current organization requirements for a second factor."
  @spec policy() :: policy()
  def policy do
    values = Settings.current_values([@authority_mfa, @all_mfa])
    %{authority_mfa: values[@authority_mfa] or values[@all_mfa], all_mfa: values[@all_mfa]}
  end

  @doc "Whether authentication is fresh enough for a sensitive action."
  @spec recent?(DateTime.t() | nil) :: boolean()
  def recent?(%DateTime{} = timestamp) do
    now = DateTime.utc_now()

    DateTime.compare(timestamp, now) != :gt and
      DateTime.diff(now, timestamp) < UserToken.authentication_freshness_seconds()
  end

  def recent?(_timestamp), do: false

  @doc "Checks the current second-factor requirements for the scope and compiled environment."
  @spec assured?(Scope.t() | nil, atom()) :: boolean()
  def assured?(scope, build_environment), do: assured?(scope, build_environment, policy())

  @doc "`assured?/2` under an already-read `policy/0`."
  @spec assured?(Scope.t() | nil, atom(), policy()) :: boolean()
  def assured?(%Scope{user: %User{identity_source: "external"} = user}, _env, _policy),
    do: OIDC.assured?(user, UserToken.authentication_freshness_seconds())

  def assured?(%Scope{} = scope, build_environment, policy) do
    password_and_factor?(scope) or unenrolled_password?(scope, policy) or
      (development_owner?(scope, build_environment) and not authority_mfa?(scope.role, policy) and
         recent_primary?(scope))
  end

  def assured?(_, _, _), do: false

  @doc "Whether a signed-in local user still needs to enroll to make a protected change."
  @spec needs_enrollment?(scope :: Scope.t() | nil) :: boolean()
  def needs_enrollment?(%Scope{
        user: %User{identity_source: "local", totp_secret: nil, role: role}
      }),
      do: authority_mfa?(role, policy())

  def needs_enrollment?(_scope), do: false

  @doc "Whether this current account can use development's optional enrollment policy."
  @spec development_owner?(Scope.t() | nil, atom()) :: boolean()
  def development_owner?(
        %Scope{
          actor_type: :human,
          role: "owner",
          user: %User{
            status: "active",
            role: "owner",
            confirmed_at: %DateTime{},
            totp_secret: nil
          }
        },
        :dev
      ),
      do: true

  def development_owner?(_, _), do: false

  defp unenrolled_password?(
         %Scope{
           actor_type: :human,
           authenticated_method: "password",
           user: %User{
             status: "active",
             confirmed_at: %DateTime{},
             totp_secret: nil,
             hashed_password: password,
             role: role
           }
         } = scope,
         policy
       )
       when is_binary(password),
       do: not authority_mfa?(role, policy) and recent_primary?(scope)

  defp unenrolled_password?(_, _policy), do: false

  @doc "Whether `role` must hold an authenticator under `policy` before it may act."
  @spec authority_mfa?(role :: String.t() | nil, policy :: policy()) :: boolean()
  def authority_mfa?(role, policy),
    do:
      Map.get(policy, :all_mfa, false) or
        (role in @authority_roles and Map.get(policy, :authority_mfa, false))

  defp password_and_factor?(%Scope{
         authenticated_at: auth,
         mfa_verified_at: mfa,
         authenticated_method: method
       })
       when method in ["password", "passkey"], do: recent?(auth) and recent?(mfa)

  defp password_and_factor?(_scope), do: false

  defp recent_primary?(%Scope{
         auth_session_id: id,
         user: %User{auth_session_id: id},
         authenticated_method: method,
         authenticated_at: auth
       })
       when is_binary(id) and method in ["password", "magic_link"], do: recent?(auth)

  defp recent_primary?(_scope), do: false
end
