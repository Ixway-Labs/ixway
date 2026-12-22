defmodule Ixway.Admin.Operations.RoutingProfileDelete do
  @moduledoc """
  Delete a routing profile that is not a subscription pool.

  Tier 2 ("change routing order, strategy, fallback targets or policy
  defaults"). See `Ixway.Admin.Operation`.

  ## Arguments

  `name` names the profile; other arguments are refused. A subscription pool
  profile is refused here and keeps `subscription.pool.delete`.

  ## Checks, fence and write

  The profile must exist in the topology the plan's earlier operations leave
  (`describe/3`). It is refused while an organization, team, person, project
  or active key default names it (`Ixway.Operator.RoutingChanges.default_holders/1`),
  and the refusal names each default to change first, and while an
  experiment that has not stopped routes through it. Removing it must leave a
  topology `Ixway.Operator.GatewayConfig` accepts.

  The approval page shows the profile's saved settings as the before text
  (`Ixway.Operator.RoutingChanges.profile_text/1`), which is also what
  re-creating it needs, and how many active keys may name it. There is no
  `change.restore` for a topology change: undoing the delete means creating
  the profile again with `routing.profile.put`.

  The fence is the profile's revision
  (`Ixway.Operator.GatewayEditor.profile_revision/1`). The write is
  `Ixway.Operator.RoutingChanges.delete_profile/3`, the Profiles page's own
  path, which re-checks authority with assurance, the fence and the defaults
  under the topology lock. `topology/2` lets a later operation in the plan
  see the profile gone.
  """
  @behaviour Ixway.Admin.Operation

  alias Ixway.Admin.Operations
  alias Ixway.Operator.{Connections, GatewayEditor, RoutingChanges}
  alias Ixway.Org.RoutingPolicy.Tree

  @impl true
  def kind, do: "routing.profile.delete"

  @impl true
  def tier, do: 2

  @impl true
  def summary,
    do:
      "Delete a routing profile by name. Subscription pools use subscription.pool.delete; " <>
        "routing defaults that name the profile must be changed first."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["name"],
      "properties" => %{
        "name" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => 128,
          "description" => "The profile's name, as list_routing_profiles shows it."
        }
      }
    }

  @impl true
  def cast(%{"name" => name} = args)
      when map_size(args) == 1 and is_binary(name) and byte_size(name) in 1..128,
      do: {:ok, %{"name" => name}}

  def cast(_args), do: {:error, "Name the routing profile to delete, and nothing else."}

  @impl true
  def may_plan?(scope), do: RoutingChanges.permitted?(scope)

  @impl true
  def permitted?(scope, _params), do: may_plan?(scope)

  @impl true
  def describe(scope, params), do: describe(scope, params, [])

  @impl true
  def describe(_scope, %{"name" => name} = params, prior) do
    document = Operations.planned_topology(prior)

    with {:ok, saved} <- profile(document, name),
         :ok <- no_defaults(name),
         :ok <- no_experiment(name),
         {:ok, _} <- topology(document, params) do
      {:ok,
       %{
         label: "Delete routing profile",
         target: "routing profile #{name}",
         before: RoutingChanges.profile_text(saved),
         after: "Profile removed",
         consequences: [
           "Requests naming #{name} will be refused. Update clients that name it before deleting it.",
           "Active keys that may name #{name} as their model now: #{Tree.reach(Tree.rows(), name).nameable}.",
           "Key and project allowlists stay unchanged; recorded decisions and usage history are kept.",
           "This cannot be undone with change.restore. To undo it, create the profile again " <>
             "with routing.profile.put from the settings shown before."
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
    with {:ok, saved} <- profile(document, name),
         do:
           GatewayEditor.delete_profile(document, %{
             "name" => name,
             "expected" => GatewayEditor.profile_revision(saved)
           })
  end

  @impl true
  def apply(scope, %{"name" => name}, %{"profile" => name, "revision" => revision}) do
    with {:ok, _} <- profile(Connections.stored_document(), name),
         {:ok, _} <- RoutingChanges.delete_profile(scope, name, revision),
         do: {:ok, %{summary: "Deleted routing profile #{name}."}}
  end

  def apply(_scope, _params, _fence), do: {:error, :stale_revision}

  defp profile(document, name) do
    case RoutingChanges.saved_profile(document, name) do
      %{"subscription_pool" => %{}} ->
        {:error, "#{name} is a subscription pool; delete it with subscription.pool.delete."}

      %{} = saved ->
        {:ok, saved}

      nil ->
        {:error, "There is no routing profile named #{name}."}
    end
  end

  defp no_defaults(name) do
    case RoutingChanges.default_holders(name) do
      [] ->
        :ok

      holders ->
        {:error,
         "#{name} is still the routing default of #{Enum.join(holders, ", ")}. " <>
           "Change those defaults with routing.policy.default (or on the key) and apply that first."}
    end
  end

  defp no_experiment(name) do
    if RoutingChanges.in_experiment?(name),
      do: {:error, "An experiment routes through #{name}. Stop it before deleting the profile."},
      else: :ok
  end
end
