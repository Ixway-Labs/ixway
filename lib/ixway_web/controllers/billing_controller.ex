defmodule IxwayWeb.BillingController do
  @moduledoc "Billing proposals, governance transitions and statement previews for the authenticated administrator."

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

  alias Ixway.Billing.{Governance, Statements}
  alias IxwayWeb.ErrorEnvelope

  # This identity is established by AdminAuth. Request fields never choose it.

  @doc "Lists billing governance documents for the requested scope."
  @spec index(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def index(conn, %{"scope_id" => scope}) do
    case Governance.list(scope, conn.assigns.admin_actor) do
      {:ok, docs} ->
        json(conn, %{
          data: Enum.map(docs, &(Governance.snapshot(&1) |> Map.put("state", &1.state)))
        })

      error ->
        failure(conn, error)
    end
  end

  @doc "Returns one billing document as visible to the authenticated administrator."
  @spec show(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def show(conn, %{"scope_id" => scope, "id" => id}) do
    case Governance.get(scope, id, conn.assigns.admin_actor) do
      {:ok, doc} -> json(conn, %{data: present(doc, conn.assigns.admin_actor)})
      error -> failure(conn, error)
    end
  end

  @doc "Proposes a billing document for review."
  @spec create(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create(conn, %{"scope_id" => scope, "kind" => kind, "body" => body}) do
    case Governance.propose(scope, kind, body, conn.assigns.admin_actor) do
      {:ok, doc} ->
        conn |> put_status(:created) |> json(%{data: present(doc, conn.assigns.admin_actor)})

      error ->
        failure(conn, error)
    end
  end

  def create(conn, _), do: failure(conn, {:error, :invalid_document})

  @doc "Applies the requested governance transition under the authenticated actor."
  @spec transition(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def transition(conn, %{
        "scope_id" => scope,
        "id" => id,
        "action" => action,
        "revision" => revision
      }) do
    case Governance.transition(scope, id, action, revision, conn.assigns.admin_actor) do
      {:ok, doc} -> json(conn, %{data: present(doc, conn.assigns.admin_actor)})
      error -> failure(conn, error)
    end
  end

  def transition(conn, _), do: failure(conn, {:error, :invalid_document})

  @doc "Previews a statement under the selected scope and reporting options."
  @spec preview(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def preview(conn, %{"scope_id" => scope} = params) do
    case Statements.preview(scope, Map.delete(params, "scope_id"), conn.assigns.admin_actor) do
      {:ok, report} -> json(conn, %{data: report})
      error -> failure(conn, error)
    end
  end

  defp present(doc, actor) do
    doc
    |> Statements.present(actor)
    |> Map.put(
      "events",
      Enum.map(
        Governance.events(doc.id),
        &Map.take(&1, [:action, :actor, :authority_mode, :revision, :inserted_at])
      )
    )
  end

  # The reason is the type, and the status is the type's own
  # (`IxwayWeb.ErrorEnvelope.status/1`): a document that moved on since the
  # request was made is a 409, a body that fails validation a 422.
  defp failure(conn, {:error, reason}) do
    type = ErrorEnvelope.known_type(reason, :invalid_document)
    ErrorEnvelope.reply(conn, type, message(type))
  end

  @messages %{
    forbidden:
      "The admin token has no financial authority for this scope. Ask for the scope's " <>
        "grants to include this action.",
    not_found: "No billing document with that id exists in this scope.",
    stale_revision:
      "The document has changed since that revision. Read it again and send its current " <>
        "revision.",
    invalid_transition: "That action does not apply to the document in its current state.",
    retired_document_kind:
      "Savings agreements, quarterly statements and statement adjustments can no longer be " <>
        "proposed, approved or activated. Existing ones stay readable, verifiable and " <>
        "retirable; only route prices (kind tariff) can be proposed.",
    already_approved: "This approval has already been given.",
    independent_approval_required:
      "This approval must come from a different approver than the one who proposed it.",
    approval_authority_changed:
      "The approver's authority changed after approving. Approve the document again.",
    invalid_scope: "The scope must be a project id (a UUID).",
    document_too_large: "The document body is too large. Send a smaller document.",
    invalid_statement_period:
      "The statement period is invalid. Send from and to as ISO 8601 timestamps, with from " <>
        "before to.",
    unqualified_pricing: "The route price is not qualified for billing use."
  }

  defp message(type),
    do:
      Map.get(
        @messages,
        type,
        "The billing document is invalid or incomplete. Check its body against the billing " <>
          "guide and send it again."
      )
end
