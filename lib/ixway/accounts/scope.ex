defmodule Ixway.Accounts.Scope do
  @moduledoc """
  Defines the scope of the caller to be used throughout the app.

  The `Ixway.Accounts.Scope` allows public interfaces to receive
  information about the caller, such as if the call is initiated from an
  end-user, and if so, which user. Additionally, such a scope can carry fields
  such as "super user" or other privileges for use in authorization checks,
  or to ensure specific code paths can only be accessed for a given scope.

  It is useful for logging as well as for scoping pubsub subscriptions and
  broadcasts when a caller subscribes to an interface or performs a particular
  action.

  Feel free to extend the fields on this struct to fit the needs of
  growing application requirements.
  """

  @type t :: %__MODULE__{}
  defstruct user: nil,
            actor_type: :human,
            actor_id: nil,
            role: nil,
            access_version: nil,
            permissions: MapSet.new(),
            project_grants: [],
            unit_grants: [],
            self_content: false,
            authenticated_at: nil,
            authenticated_method: nil,
            mfa_verified_at: nil,
            auth_session_id: nil

  @doc """
  Creates a scope for the given user.

  Returns nil if no user is given.
  """
  @spec for_user(user :: map() | nil) :: t() | nil
  def for_user(user), do: Ixway.Access.scope(user)
end
