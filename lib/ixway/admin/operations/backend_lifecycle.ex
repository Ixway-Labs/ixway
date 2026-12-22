defmodule Ixway.Admin.Operations.BackendLifecycle do
  @moduledoc """
  Set a backend to ready, draining or disabled.

  Tier 2. See `Ixway.Admin.Operation`.

  Draining stops new requests and queued dispatches while running ones
  finish; disabling does the same and also takes the backend out of the
  readiness and capacity checks; ready resumes it. Routes and credentials
  are kept either way.

  A change that leaves a routing profile with no ready target, fallbacks
  included, is not refused: an operator must be able to drain a failing
  provider during an incident even when it is a profile's only target, and
  refusing would make an approved plan depend on edits elsewhere. Instead
  its consequences lead with a warning per such profile, naming the
  organization, team and project defaults that use it and counting the
  active keys that reach it, so the person approving sees that those
  requests will be refused with no route.

  It commits through `Ixway.Operator.GatewayChanges.change_lifecycle/4`, as
  the providers table's Drain, Disable and Resume do, fenced on the
  backend's lifecycle only. It is described against the topology the plan's
  earlier operations leave (`describe/3`), and `topology/2` lets later
  operations see the new state.
  """
  @behaviour Ixway.Admin.Operation

  alias Ixway.Admin.Operations
  alias Ixway.Operator.{GatewayChanges, GatewayEditor}

  @lifecycles ~w(ready draining disabled)

  @impl true
  def kind, do: "backend.lifecycle"

  @impl true
  def tier, do: 2

  @impl true
  def summary,
    do:
      "Set a backend to ready, draining (running requests finish, no new ones) or disabled. " <>
        "The description warns when a routing profile is left with no ready target."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["backend", "lifecycle"],
      "properties" => %{
        "backend" => %{"type" => "string", "description" => "The backend ID."},
        "lifecycle" => %{
          "type" => "string",
          "enum" => @lifecycles,
          "description" => "ready to resume, draining or disabled."
        }
      }
    }
  end

  @impl true
  def cast(%{"backend" => backend, "lifecycle" => lifecycle} = args)
      when is_binary(backend) and backend != "" do
    cond do
      Map.keys(args) -- ["backend", "lifecycle"] != [] ->
        {:error, "Pass only backend and lifecycle."}

      lifecycle not in @lifecycles ->
        {:error, "Give lifecycle as ready, draining or disabled."}

      true ->
        {:ok, %{"backend" => backend, "lifecycle" => lifecycle}}
    end
  end

  def cast(_args),
    do: {:error, "Pass backend (an ID) and lifecycle (ready, draining or disabled)."}

  @impl true
  def permitted?(scope, _params), do: GatewayChanges.permitted?(scope)

  @impl true
  def may_plan?(scope), do: permitted?(scope, %{})

  @impl true
  def describe(scope, params), do: describe(scope, params, [])

  @impl true
  def describe(_scope, %{"backend" => backend, "lifecycle" => lifecycle}, prior) do
    document = Operations.planned_topology(prior)

    case GatewayChanges.check_lifecycle(document, backend, lifecycle) do
      {:ok, _proposal} ->
        before = GatewayChanges.lifecycle(document, backend)

        {:ok,
         %{
           label: label(lifecycle),
           target: backend,
           before: before,
           after: lifecycle,
           consequences: GatewayChanges.lifecycle_consequences(document, backend, lifecycle),
           fence: %{"backend" => backend, "lifecycle" => before},
           egress: []
         }}

      {:error, reason} ->
        {:error, message(reason)}
    end
  end

  @impl true
  def topology(document, %{"backend" => backend, "lifecycle" => lifecycle}),
    do: GatewayEditor.backend_lifecycle(document, {backend, lifecycle})

  defp label("draining"), do: "Drain backend"
  defp label("disabled"), do: "Disable backend"
  defp label("ready"), do: "Resume backend"

  @impl true
  def apply(
        scope,
        %{"backend" => backend, "lifecycle" => lifecycle},
        %{"backend" => backend, "lifecycle" => expected}
      ) do
    case GatewayChanges.change_lifecycle(scope, backend, lifecycle, expected) do
      {:ok, _document} -> {:ok, %{summary: "#{backend} is now #{lifecycle}."}}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  def apply(_scope, _params, _fence), do: {:error, :stale_revision}

  defp message(reason) when is_binary(reason), do: reason
  defp message(:forbidden), do: "This needs current permission to configure the gateway."
  defp message(:stale_revision), do: "The backend's lifecycle changed since this was planned."
  defp message(_reason), do: "The backend's lifecycle could not be changed."
end
