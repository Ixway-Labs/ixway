defmodule Ixway.Admin.Operations.SubscriptionPoolDelete do
  @moduledoc "Deletes a named subscription pool through the existing checked routing-profile writer."
  @behaviour Ixway.Admin.Operation
  alias Ixway.Admin.Operations
  alias Ixway.Operator.{Connections, GatewayEditor, RoutingChanges}

  @impl true
  def kind, do: "subscription.pool.delete"
  @impl true
  def tier, do: 2
  @impl true
  def summary,
    do:
      "Delete a named subscription pool, retaining its connections, credentials and reserves. Referenced routing defaults must be changed first."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["name"],
      "properties" => %{"name" => %{"type" => "string", "minLength" => 1, "maxLength" => 128}}
    }

  @impl true
  def cast(%{"name" => name} = args)
      when map_size(args) == 1 and is_binary(name) and byte_size(name) in 1..128,
      do: {:ok, %{"name" => name}}

  def cast(_args), do: {:error, "Name the subscription pool profile to delete."}
  @impl true
  def may_plan?(scope), do: RoutingChanges.permitted?(scope)
  @impl true
  def permitted?(scope, _params), do: may_plan?(scope)
  @impl true
  def describe(scope, params), do: describe(scope, params, [])
  @impl true
  def describe(_scope, %{"name" => name} = params, prior) do
    document = Operations.planned_topology(prior)

    with {:ok, saved} <- pool(document, name),
         {:ok, _} <- topology(document, params) do
      {:ok,
       %{
         label: "Delete subscription pool",
         target: name,
         before: RoutingChanges.profile_text(saved),
         after: "Pool removed",
         consequences: [
           "Requests naming this pool will be refused. Change any routing defaults that name it before deleting it.",
           "Connections, credentials, allowance and owner reserves remain. Access through remaining profiles and direct model routes follows the remaining topology; removing personal scope can make targets available to other keys."
         ],
         fence: %{"profile" => name, "revision" => GatewayEditor.profile_revision(saved)},
         egress: []
       }}
    else
      {:error, reason} -> {:error, RoutingChanges.refusal(reason)}
    end
  end

  @impl true
  def topology(document, %{"name" => name}) do
    with {:ok, saved} <- pool(document, name),
         do:
           GatewayEditor.delete_profile(document, %{
             "name" => name,
             "expected" => GatewayEditor.profile_revision(saved)
           })
  end

  @impl true
  def apply(scope, %{"name" => name}, %{"profile" => name, "revision" => revision}) do
    with {:ok, _} <- pool(Connections.stored_document(), name),
         {:ok, _} <- RoutingChanges.delete_profile(scope, name, revision),
         do: {:ok, %{summary: "Deleted subscription pool #{name}; its connections remain."}}
  end

  def apply(_scope, _params, _fence), do: {:error, :stale_revision}

  defp pool(document, name) do
    case RoutingChanges.saved_profile(document, name) do
      %{"subscription_pool" => %{}} = saved -> {:ok, saved}
      _ -> {:error, "No named subscription pool has that profile ID."}
    end
  end
end
