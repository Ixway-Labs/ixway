defmodule Ixway.Access.Offboarding do
  @moduledoc """
  What a departing account still holds (ADR-0214 decision 6): the credentials
  it owns, issued or is custodian of, its live grants, and its open sessions.

  Read-only. Offboarding itself is a separate, audited command
  (`Ixway.Access.update_user/4`). Only organization-wide access managers may
  ask; the answer names credentials and sessions but never a secret or hash.
  """
  import Ecto.Query
  alias Ixway.Access
  alias Ixway.Accounts.{AccessGrant, UnitGrant, User, UserToken}
  alias Ixway.Automation.Identity
  alias Ixway.Execution.Project
  alias Ixway.Gateway.Key
  alias Ixway.MCP.Token
  alias Ixway.Org.Unit
  alias Ixway.Repo

  @doc "Lists the departing person’s remaining responsibilities for an authorized access manager."
  @spec impact(scope :: Ixway.Accounts.Scope.t() | nil, user_id :: Ecto.UUID.t()) ::
          {:ok, map()} | {:error, :forbidden | :not_found}
  def impact(scope, user_id) do
    with true <- Access.org_access_manager?(scope) || {:error, :forbidden},
         {:ok, id} <- cast(user_id),
         %User{} = user <- Repo.get(User, id) || {:error, :not_found} do
      {:ok, build(user)}
    end
  end

  defp cast(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      _ -> {:error, :not_found}
    end
  end

  defp build(user) do
    now = DateTime.utc_now(:second)

    %{
      user: %{id: user.id, email: user.email, role: user.role, status: user.status},
      keys: keys(user.id, now),
      automation_keys: automation_keys(user.id, now),
      mcp_tokens:
        Repo.aggregate(
          from(t in Token,
            where: t.user_id == ^user.id and t.status == "active" and t.expires_at > ^now
          ),
          :count
        ),
      subscriptions: subscriptions(user.id),
      project_grants: project_grants(user.id, now),
      unit_grants: unit_grants(user.id, now),
      sessions: sessions(user.id)
    }
  end

  # Personal and service credentials the account owns, is custodian of, or
  # issued. Revoked keys no longer authenticate and are left out.
  defp keys(user_id, now) do
    Repo.all(
      from k in Key,
        where: k.status in ["active", "qualified"],
        where: is_nil(k.expires_at) or k.expires_at > ^now,
        where:
          k.owner_user_id == ^user_id or k.service_custodian_user_id == ^user_id or
            k.issued_by_user_id == ^user_id,
        order_by: [asc: k.name, asc: k.id],
        select: %{
          id: k.id,
          name: k.name,
          custody_kind: k.custody_kind,
          project_id: k.project_id,
          expires_at: k.expires_at,
          owner_user_id: k.owner_user_id,
          service_custodian_user_id: k.service_custodian_user_id
        }
    )
    |> Enum.map(fn key ->
      relation =
        cond do
          key.owner_user_id == user_id -> :owner
          key.service_custodian_user_id == user_id -> :custodian
          true -> :issuer
        end

      key
      |> Map.drop([:owner_user_id, :service_custodian_user_id])
      |> Map.put(:relation, relation)
    end)
  end

  defp subscriptions(user_id) do
    Repo.all(
      from a in Ixway.Codex.Account,
        where: a.contributor_user_id == ^user_id and a.state != "revoked",
        order_by: [asc: a.label, asc: a.id],
        select: %{id: a.id, label: a.label, state: a.state}
    )
  end

  defp automation_keys(user_id, now) do
    Repo.all(
      from i in Identity,
        where: i.custodian_user_id == ^user_id and i.status == "active",
        where: is_nil(i.expires_at) or i.expires_at > ^now,
        order_by: [asc: i.name, asc: i.id],
        select: %{id: i.id, name: i.name, global: i.global, expires_at: i.expires_at}
    )
  end

  defp project_grants(user_id, now) do
    Repo.all(
      from g in AccessGrant,
        join: p in Project,
        on: p.id == g.project_id,
        where: g.user_id == ^user_id and p.status == "active",
        where: is_nil(g.expires_at) or g.expires_at > ^now,
        order_by: [asc: p.slug],
        select: %{
          id: g.id,
          project_id: g.project_id,
          project: p.name,
          role: g.role,
          expires_at: g.expires_at,
          active: is_nil(g.expires_at) or g.expires_at > ^now
        }
    )
  end

  defp unit_grants(user_id, now) do
    Repo.all(
      from g in UnitGrant,
        join: u in Unit,
        on: u.id == g.org_unit_id,
        where: g.user_id == ^user_id and (is_nil(g.expires_at) or g.expires_at > ^now),
        order_by: [asc: u.path],
        select: %{
          id: g.id,
          org_unit_id: g.org_unit_id,
          unit: u.name,
          path: u.path,
          expires_at: g.expires_at,
          active: is_nil(g.expires_at) or g.expires_at > ^now
        }
    )
  end

  # Use the same session eligibility as sign-in and scope refresh.
  # Token and hash columns are never selected.
  defp sessions(user_id) do
    Repo.all(
      from t in UserToken.valid_sessions_query(),
        where: t.user_id == ^user_id,
        order_by: [desc: t.inserted_at, asc: t.id],
        select: %{
          id: t.id,
          context: t.context,
          authenticated_method: t.authenticated_method,
          authenticated_at: t.authenticated_at,
          inserted_at: t.inserted_at
        }
    )
  end
end
