defmodule IxwayWeb.CodexAccountController do
  @moduledoc "Administrative API for Codex account credentials, policy and lifecycle changes."

  use IxwayWeb, :controller

  alias IxwayWeb.CheckedCommand
  alias IxwayWeb.Plugs.AdminAuth

  @spec action(conn :: Plug.Conn.t(), opts :: keyword()) :: Plug.Conn.t()
  def action(conn, _opts) do
    CheckedCommand.run_http(
      conn,
      &AdminAuth.permitted_route?(conn, &1),
      fn staged -> apply(__MODULE__, action_name(conn), [staged, conn.params]) end
    )
  end

  alias Ixway.Accounts.Scope
  alias Ixway.Codex.Accounts
  alias IxwayWeb.ErrorEnvelope

  @doc "Lists configured Codex accounts."
  @spec index(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def index(conn, _), do: json(conn, %{data: Accounts.list()})

  @doc "Imports a Codex account for gateway use."
  @spec create(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create(conn, params), do: respond(conn, Accounts.import(params, actor_id(conn)))

  @doc "Reimports credentials for an existing Codex account."
  @spec replace(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def replace(conn, %{"id" => id} = params),
    do: respond(conn, Accounts.reimport(id, params, actor_id(conn)))

  @doc "Updates the selected account's usage policy."
  @spec policy(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def policy(conn, %{"id" => id, "policy" => policy}),
    do: respond(conn, Accounts.update_policy(id, policy, actor_id(conn)))

  # No `policy` field at all. `invalid_policy` is the code this has always
  # answered, and published codes stay (ADR-0136 decision 3).
  def policy(conn, _), do: respond(conn, {:error, :invalid_policy})

  @doc "Applies an account lifecycle action or reconnects an existing account."
  @spec transition(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def transition(conn, %{"id" => id, "action" => "reconnect"} = params),
    do: respond(conn, Accounts.reconnect(id, params, actor_id(conn)))

  def transition(conn, %{"id" => id, "action" => action}),
    do: respond(conn, Accounts.transition(id, action, actor_id(conn)))

  # AdminAuth verifies this scope, and CheckedCommand rechecks its authority
  # under the access lock. The display-oriented admin_actor may be prefixed;
  # lifecycle events accept UUIDs only. The deployment recovery bearer has no
  # named actor, so its existing nil attribution is retained.
  defp actor_id(%{assigns: %{current_scope: %Scope{actor_type: type, actor_id: id}}})
       when type in [:human, :service] do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  defp actor_id(_conn), do: nil

  defp respond(conn, {:ok, account}), do: json(conn, %{data: account})

  # The reason is the type, and the status is the type's own
  # (`IxwayWeb.ErrorEnvelope.status/1`): an unknown id is a 404, an account
  # the change conflicts with a 409, a malformed upload or policy a 422.
  defp respond(conn, {:error, reason}) do
    type = ErrorEnvelope.known_type(reason, :invalid_request)
    ErrorEnvelope.reply(conn, type, message(reason))
  end

  @messages %{
    invalid_codex_import:
      "That is not a Codex sign-in file ixway can read. Upload the auth.json Codex wrote " <>
        "after signing in with ChatGPT.",
    account_already_imported:
      "This ChatGPT account is already imported. Replace its sign-in on the existing " <>
        "account instead.",
    account_identity_changed:
      "The new sign-in is for a different ChatGPT account. Import it as a new account.",
    account_limit: "This instance already holds the most Codex accounts it allows (128).",
    not_found: "No Codex account with that id.",
    invalid_action: "The action must be pause, resume, revoke or reconnect.",
    invalid_contributor: "Choose an active local human contributor.",
    contributor_inactive:
      "The contributor is inactive. Reactivate them before explicitly resuming.",
    contribution_withdrawn:
      "The contributor permanently withdrew this account; it cannot be restored.",
    reimport_required:
      "The account cannot do that in its current state. Replace its sign-in first.",
    fresh_login_required:
      "This login is expired, expires soon, or still contains the refresh token Ixway " <>
        "already owns. Sign in to ChatGPT again with a dedicated Codex login, then " <>
        "choose its new auth.json file.",
    stale_revision:
      "This account changed while you were reconnecting it. Reload its current " <>
        "details and choose the fresh login again.",
    busy:
      "Ixway is refreshing this account. Wait for that check to finish, then " <>
        "reload the account before reconnecting it.",
    invalid_account_policy:
      "Send a policy object with the models and key_ids this account may serve and, " <>
        "optionally, its declared subscription costs.",
    invalid_policy:
      "Send a policy object with the models and key_ids this account may serve and, " <>
        "optionally, its declared subscription costs."
  }

  defp message({:backend_sync_failed, _reason}),
    do:
      "Policy unchanged: the attached backend's models could not be synchronized. " <>
        "Review the gateway topology under Providers & Models."

  defp message(type),
    do:
      Map.get(
        @messages,
        type,
        "The Codex account change was refused. Check the request against the pooling guide " <>
          "and send it again."
      )
end
