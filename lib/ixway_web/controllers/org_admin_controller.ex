defmodule IxwayWeb.OrgAdminController do
  @moduledoc """
  The org model over the authenticated admin API (ADR-0063): principals,
  units, memberships and identity bindings, the same operations the
  Settings "People & teams" section performs, through `Ixway.Admin`.

  Nothing is deleted. A principal or unit is retired by `PATCH`ing its
  status; a membership or identity binding is *ended* by `DELETE`, which
  sets `valid_until` and keeps the row so history resolves the way it did.
  """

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

  alias Ixway.Execution.Project
  alias Ixway.Org
  alias IxwayWeb.ErrorEnvelope

  @doc "Returns the organization's unit hierarchy."
  @spec tree(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def tree(conn, _params),
    do:
      json(conn, %{
        data: Enum.map(Org.tree(conn.assigns.current_scope, project_id(conn)), &tree_json/1)
      })

  @doc "Lists the organization's reporting principals."
  @spec principals(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def principals(conn, _params),
    do:
      json(conn, %{
        data: Enum.map(Org.roster(conn.assigns.current_scope, project_id(conn)), &roster_json/1)
      })

  @doc "Creates a reporting principal under current authority."
  @spec create_principal(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create_principal(conn, params) do
    case Org.create_principal(conn.assigns.current_scope, params) do
      {:ok, principal} -> conn |> put_status(:created) |> json(%{data: principal_json(principal)})
      {:error, changeset} -> validation_error(conn, changeset)
    end
  end

  @doc "Applies changes to the selected reporting principal."
  @spec update_principal(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def update_principal(conn, %{"principal_id" => id} = params) do
    case Org.update_principal(conn.assigns.current_scope, id, Map.delete(params, "principal_id")) do
      {:ok, principal} -> json(conn, %{data: principal_json(principal)})
      {:error, :not_found} -> not_found(conn, "No principal with id #{id}.")
      {:error, changeset} -> validation_error(conn, changeset)
    end
  end

  @doc "Lists the organization's reporting units."
  @spec units(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def units(conn, _params),
    do:
      json(conn, %{
        data: Enum.map(Org.list_units(conn.assigns.current_scope, project_id(conn)), &unit_json/1)
      })

  @doc "Adds a unit to the reporting hierarchy."
  @spec create_unit(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create_unit(conn, params) do
    case Org.create_unit(conn.assigns.current_scope, params) do
      {:ok, unit} -> conn |> put_status(:created) |> json(%{data: unit_json(unit)})
      {:error, changeset} -> validation_error(conn, changeset)
    end
  end

  @doc "Applies changes to an existing unit."
  @spec update_unit(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def update_unit(conn, %{"unit_id" => id} = params) do
    case Org.update_unit(conn.assigns.current_scope, id, Map.delete(params, "unit_id")) do
      {:ok, unit} -> json(conn, %{data: unit_json(unit)})
      {:error, :not_found} -> not_found(conn, "No unit with id #{id}.")
      {:error, changeset} -> validation_error(conn, changeset)
    end
  end

  @doc "Lists the selected principal's unit memberships."
  @spec memberships(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def memberships(conn, %{"principal_id" => principal_id}) do
    json(conn, %{
      data:
        Enum.map(
          Org.list_memberships(conn.assigns.current_scope, principal_id),
          &membership_json/1
        )
    })
  end

  @doc "Records a principal's membership in a reporting unit."
  @spec create_membership(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create_membership(conn, params) do
    case Org.create_membership(conn.assigns.current_scope, params) do
      {:ok, membership} ->
        conn |> put_status(:created) |> json(%{data: membership_json(membership)})

      {:error, changeset} ->
        validation_error(conn, changeset)
    end
  end

  @doc "Ends the selected membership at the current time."
  @spec end_membership(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def end_membership(conn, %{"membership_id" => id}) do
    case Org.end_membership(conn.assigns.current_scope, id, DateTime.utc_now()) do
      {:ok, membership} -> json(conn, %{data: membership_json(membership)})
      {:error, :not_found} -> not_found(conn, "No membership with id #{id}.")
      {:error, changeset} -> validation_error(conn, changeset)
    end
  end

  @doc "Lists attribution identities matching the requested filters."
  @spec identities(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def identities(conn, params) do
    opts = if id = params["principal_id"], do: [principal_id: id], else: []

    json(conn, %{
      data: Enum.map(Org.list_identities(conn.assigns.current_scope, opts), &identity_json/1)
    })
  end

  @doc "Assigns an attribution identity to a principal."
  @spec claim_identity(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def claim_identity(conn, params) do
    case Org.claim_identity(conn.assigns.current_scope, params) do
      {:ok, identity} -> conn |> put_status(:created) |> json(%{data: identity_json(identity)})
      {:error, changeset} -> validation_error(conn, changeset)
    end
  end

  @doc "Ends the selected attribution claim at the current time."
  @spec release_identity(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def release_identity(conn, %{"identity_id" => id}) do
    case Org.release_identity(conn.assigns.current_scope, id, DateTime.utc_now()) do
      {:ok, identity} -> json(conn, %{data: identity_json(identity)})
      {:error, :not_found} -> not_found(conn, "No identity binding with id #{id}.")
      {:error, changeset} -> validation_error(conn, changeset)
    end
  end

  # The documented preset: floor of ten, no per-person narratives. Two
  # audited setting writes attributed to the API, like `PUT /settings/:key`.
  @doc "Reports enterprise readiness under the caller's current disclosure authority."
  @spec enterprise_posture(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def enterprise_posture(conn, _params) do
    case Org.enterprise_posture_checked(conn.assigns.current_scope, "api") do
      :ok ->
        json(conn, %{data: %{min_group_size: 10, individual_narratives: false}})

      {:error, key, reason} ->
        ErrorEnvelope.reply(
          conn,
          ErrorEnvelope.known_type(reason, :invalid_value),
          "The enterprise posture could not be applied because setting #{key} refused it" <>
            if(is_binary(reason), do: ": #{reason}.", else: "."),
          %{"setting" => key}
        )
    end
  end

  ## JSON shapes

  defp roster_json(%{principal: principal, unit: unit, identities: identities}) do
    principal
    |> principal_json()
    |> Map.put(:unit, unit && unit_json(unit))
    |> Map.put(:identities, Enum.map(identities, &identity_json/1))
  end

  defp principal_json(principal) do
    %{
      id: principal.id,
      project_id: principal.project_id,
      kind: principal.kind,
      display_name: principal.display_name,
      external_ref: principal.external_ref,
      owner_principal_id: principal.owner_principal_id,
      status: principal.status,
      # ADR-0086: the routing default a key inherits when it carries none of
      # its own. Settable through `PATCH /api/admin/org/principals/:principal_id`; the
      # changeset casts it and nothing validates it against the configured
      # intents, because intents are reloadable config.
      default_intent: principal.default_intent,
      # ADR-0090 decision 1: when true, that default claims every key bound
      # to this principal even where the key carries one of its own.
      default_intent_override: principal.default_intent_override
    }
  end

  defp unit_json(unit) do
    %{
      id: unit.id,
      project_id: unit.project_id,
      parent_id: unit.parent_id,
      kind: unit.kind,
      name: unit.name,
      path: unit.path,
      status: unit.status,
      # ADR-0086: inherited down the tree — the nearest active ancestor
      # carrying one wins.
      default_intent: unit.default_intent,
      # ADR-0090 decisions 1 and 2: an override claims every key beneath the
      # unit, and among overrides the least specific one wins.
      default_intent_override: unit.default_intent_override
    }
  end

  defp tree_json(%{unit: unit, members: members, children: children}) do
    unit
    |> unit_json()
    |> Map.put(:members, members)
    |> Map.put(:children, Enum.map(children, &tree_json/1))
  end

  defp membership_json(membership) do
    %{
      id: membership.id,
      principal_id: membership.principal_id,
      org_unit_id: membership.org_unit_id,
      valid_from: membership.valid_from,
      valid_until: membership.valid_until,
      primary: membership.primary
    }
  end

  defp identity_json(identity) do
    %{
      id: identity.id,
      principal_id: identity.principal_id,
      project_id: identity.project_id,
      source_key_id: identity.source_key_id,
      kind: identity.kind,
      value: identity.value,
      source: identity.source,
      valid_from: identity.valid_from,
      valid_until: identity.valid_until
    }
  end

  defp not_found(conn, message), do: ErrorEnvelope.reply(conn, :not_found, message)

  defp validation_error(conn, %Ecto.Changeset{} = changeset),
    do: ErrorEnvelope.invalid(conn, changeset)

  defp validation_error(conn, reason),
    do:
      ErrorEnvelope.reply(
        conn,
        ErrorEnvelope.known_type(reason, :invalid_request),
        "This action is unavailable under the current authority or state."
      )

  defp project_id(conn), do: conn.params["project_id"] || Project.default_id()
end
