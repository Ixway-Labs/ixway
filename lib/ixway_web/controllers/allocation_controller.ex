defmodule IxwayWeb.AllocationController do
  @moduledoc "Admin-only permanent incarnation fences and attested quarantine recovery."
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

  alias Ixway.Repo
  alias Ixway.Routing.{ControlState, Reclamation}
  alias IxwayWeb.ErrorEnvelope

  @doc "Reports the current allocation state of a backend."
  @spec show(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def show(conn, %{"backend" => backend}) do
    state = Repo.get(ControlState, "allocation:" <> backend)
    json(conn, %{data: if(state, do: state.document, else: %{})})
  end

  @doc "Permanently fences the specified allocation incarnation."
  @spec fence(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def fence(conn, %{"backend" => backend, "owner" => owner}) do
    respond(conn, Reclamation.fence(backend, owner, conn.assigns.admin_actor))
  end

  @doc "Releases a quarantined allocation after verifying the supplied recovery evidence."
  @spec release(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def release(conn, %{"backend" => backend, "owner" => owner} = params) do
    receipt =
      params
      |> Map.take(~w(evidence upstream_stopped))
      |> Map.put("actor", conn.assigns.admin_actor)

    respond(conn, Reclamation.release(backend, owner, params["revision"], receipt))
  end

  defp respond(conn, {:ok, data}), do: json(conn, %{data: data})

  # The type says which way the request missed, and the status is the
  # type's own (`IxwayWeb.ErrorEnvelope.status/1`): a fence that is not in
  # the state the request assumed is a 409, an owner the backend does not
  # have a 404, and a release without its attestation a 422.
  defp respond(conn, {:error, reason}) do
    type = ErrorEnvelope.known_type(reason, :conflict)
    ErrorEnvelope.reply(conn, type, message(type))
  end

  defp message(:already_fenced),
    do: "This incarnation is already fenced. Read the allocation for its revision to release it."

  defp message(:stale_fence),
    do:
      "The fence has changed since that revision, is not fenced, or was already released. " <>
        "Read the allocation again and send its current revision."

  defp message(:external_fence_required),
    do:
      "Releasing needs proof the work has stopped: send upstream_stopped: true and evidence " <>
        "(10 to 2048 characters) describing how the VM and its provider work were stopped."

  defp message(:unknown_incarnation),
    do:
      "This backend has no allocation owner by that name. Read the allocation to see its owners."

  defp message(_other),
    do: "The allocation record changed underneath this request. Read it again, then retry."
end
