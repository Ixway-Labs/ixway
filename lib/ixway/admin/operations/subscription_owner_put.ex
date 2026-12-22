defmodule Ixway.Admin.Operations.SubscriptionOwnerPut do
  @moduledoc "Reviewed subscription ownership and reserves, using Configure's checked writer."
  @behaviour Ixway.Admin.Operation
  alias Ixway.Admin.Operations
  alias Ixway.Gateway.SubscriptionPool
  alias Ixway.Operator.{GatewayChanges, GatewayConfig, SubscriptionPools}

  @impl true
  def kind, do: "subscription.owner.put"
  @impl true
  def tier, do: 2
  @impl true
  def summary,
    do:
      "Assign a connection's Ixway owner and remaining-quota reserve, or clear it with owner null. Applies across every pool and direct route."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["backend", "owner"],
      "properties" => %{
        "backend" => %{"type" => "string", "minLength" => 1, "maxLength" => 200},
        "owner" => %{
          "type" => ["object", "null"],
          "additionalProperties" => false,
          "required" => ["user_id", "reserve_percent", "window"],
          "properties" => %{
            "user_id" => %{"type" => "string", "format" => "uuid"},
            "reserve_percent" => %{"type" => "number", "minimum" => 0, "maximum" => 100},
            "window" => %{"type" => "string", "minLength" => 1, "maxLength" => 128}
          }
        }
      }
    }
  end

  @impl true
  def cast(%{"backend" => id, "owner" => owner} = args)
      when map_size(args) == 2 and is_binary(id) and byte_size(id) in 1..200 do
    owner = SubscriptionPool.owner_policy!(owner)

    {:ok,
     %{
       "backend" => id,
       "owner" => if(owner, do: Map.update!(owner, "user_id", &Ecto.UUID.cast!/1))
     }}
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  def cast(_args),
    do: {:error, "Pass backend and owner (user_id, reserve_percent, window), or owner null."}

  @impl true
  def may_plan?(scope), do: GatewayChanges.permitted?(scope)
  @impl true
  def permitted?(scope, _params), do: may_plan?(scope)
  @impl true
  def describe(scope, params), do: describe(scope, params, [])
  @impl true
  def describe(scope, %{"backend" => id, "owner" => owner}, prior) do
    document = Operations.planned_topology(prior)
    revision = SubscriptionPools.owner_revision(document, id)

    case SubscriptionPools.edit_owner(document, {id, owner, revision}) do
      {:ok, _} ->
        users = SubscriptionPools.options(scope).users

        {:ok,
         %{
           label: "Change subscription owner and reserve",
           target: id,
           before: text(get_in(document, ["subscription_owners", id]), users),
           after: text(owner, users),
           consequences: [
             "Applies through every pool and direct model route using this connection.",
             "Only the owner's authenticated personal keys can consume the reserve. Unknown protected quota refuses sharing.",
             "A reserve is an admission threshold, not a guaranteed allocation; in-flight or external work can cross it."
           ],
           fence: %{"backend" => id, "revision" => revision},
           egress: []
         }}

      {:error, reason} ->
        {:error, message(reason)}
    end
  end

  @impl true
  def topology(document, %{"backend" => id, "owner" => owner}) do
    owners = document["subscription_owners"] || %{}
    owners = if owner, do: Map.put(owners, id, owner), else: Map.delete(owners, id)
    GatewayConfig.validate(Map.put(document, "subscription_owners", owners))
  end

  @impl true
  def apply(scope, %{"backend" => id, "owner" => owner}, %{
        "backend" => id,
        "revision" => revision
      }) do
    with {:ok, _} <- SubscriptionPools.put_owner(scope, id, owner, revision),
         do: {:ok, %{summary: "Saved subscription owner and reserve for #{id}."}}
  end

  def apply(_scope, _params, _fence), do: {:error, :stale_revision}
  defp text(nil, _users), do: "Unassigned; no owner reserve"

  defp text(owner, users) do
    label =
      Enum.find_value(users, owner["user_id"], fn {label, id} ->
        if id == owner["user_id"], do: label
      end)

    "#{label} (#{owner["user_id"]}) · #{owner["reserve_percent"]}% remaining · #{owner["window"]}"
  end

  defp message(reason) when is_binary(reason), do: reason

  defp message(_reason),
    do: "Choose an existing subscription connection and an active Ixway person."
end
