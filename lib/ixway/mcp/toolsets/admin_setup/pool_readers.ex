defmodule Ixway.MCP.Toolsets.AdminSetup.PoolReaders do
  @moduledoc "Subscription inventory and owner choices under Configure's current gateway authority."
  alias Ixway.Gateway.{Registry, SubscriptionPool}
  alias Ixway.ManagedPolicy
  alias Ixway.MCP.Context
  alias Ixway.MCP.Toolsets.AdminSetup.Reach
  alias Ixway.MCP.Toolsets.Support
  alias Ixway.Operator.{Connections, SubscriptionPools}

  @note "Named pools are routing profiles. Use routing.profile.put with subscription_pool and strategy pool to create or edit, subscription.pool.delete to remove, provider.add/update subscription to configure quota policy, and subscription.owner.put for connection owners/reserves. Owner IDs come from views people/teams; exact targets from list_routing_profiles(name) and list_models. New pools default to model_selection all and follow every shared model, including new discoveries; selected keeps reviewed model/connection pairs. New subscriptions also default to all. Existing selections remain selected. available_models lists the current intersection, capped at 20. Personal pools admit only the owner's personal keys within current limits; explicit sharing through other profiles stays available. Scope does not set a routing default: use routing.policy.default. Percentages are allowance fractions, not invoices or guaranteed allocations."

  @doc "Returns the permitted subscription inventory or owner choices for the selected view."
  @spec list(args :: map(), context :: Context.t()) :: {:ok, map()} | {:error, String.t()}
  def list(args, %Context{scope: scope}) do
    cond do
      "providers" not in Reach.settings_areas(scope) ->
        {:error, "Subscription pools require access to Gateway › Providers & Models."}

      not ManagedPolicy.visible?("gateway.topology") ->
        {:error, "Subscription pools are managed by your host on this installation."}

      true ->
        document = Connections.stored_document()
        view = args["view"] || "pools"
        rows = rows(view, document, scope)
        page = Enum.slice(rows, args["offset"], args["limit"])
        next = args["offset"] + length(page)

        {:ok,
         %{
           source: "subscription_pools",
           view: view,
           items: page,
           total: length(rows),
           next_offset: if(next < length(rows), do: next),
           note: @note
         }}
    end
  end

  defp rows("pools", document, _scope) do
    for pool <- document["intents"] || [], is_map(pool["subscription_pool"]) do
      models = pool_models(pool["name"])

      %{
        name: pool["name"],
        display_name: pool["display_name"],
        subscription_pool: pool["subscription_pool"],
        connection_count: pool["targets"] |> Enum.uniq_by(& &1["backend"]) |> length(),
        target_count: length(pool["targets"]),
        available_models: Enum.take(models, 20),
        available_model_count: length(models)
      }
    end
    |> Enum.sort_by(& &1.name)
  end

  defp rows("connections", document, _scope) do
    Registry.backends()
    |> Enum.filter(&SubscriptionPool.type/1)
    |> Enum.sort_by(& &1.id)
    |> Enum.map(&connection(&1, document))
  end

  defp rows(view, _document, scope) when view in ~w(people teams) do
    options = SubscriptionPools.options(scope)
    choices = if view == "people", do: options.users, else: options.teams

    Enum.map(choices, fn {label, id} ->
      %{label: Support.untrusted(label, "person_or_team_name"), id: id}
    end)
  end

  defp pool_models(name) do
    case Registry.intent(name) do
      {:ok, intent} ->
        intent
        |> SubscriptionPool.shared_targets()
        |> Enum.map(& &1.model)
        |> Enum.uniq()
        |> Enum.sort()

      :error ->
        []
    end
  end

  @doc """
  A backend's subscription policy as `list_providers` reports it, or nil
  when it is not a subscription: its type, quota mode, plan, model
  selection and whether it is paused. Never a credential or quota path;
  `list_subscription_pools` view connections has the whole policy.
  """
  @spec policy_summary(backend :: map()) :: map() | nil
  def policy_summary(%{codex_account_id: id} = backend) when is_binary(id),
    do: %{type: SubscriptionPool.type(backend), managed_by: "chatgpt_account"}

  def policy_summary(%{subscription: %{} = policy} = backend),
    do: %{
      type: SubscriptionPool.type(backend),
      quota: policy["quota"],
      quota_adapter: policy["adapter"],
      quota_path_configured: quota_path_configured?(policy),
      subscription_type: policy["subscription_type"],
      plan: policy["plan"],
      model_selection: policy["model_selection"],
      paused: policy["paused"] == true,
      pool_id: policy["pool_id"]
    }

  def policy_summary(_backend), do: nil

  defp quota_path_configured?(policy), do: is_map(policy) and is_binary(policy["quota_path"])

  defp connection(backend, document) do
    policy = backend.subscription
    allowance = SubscriptionPool.allowance(backend)
    models = SubscriptionPool.available_models(backend)

    %{
      id: backend.id,
      label: Support.untrusted(backend.label, "backend_label"),
      type: SubscriptionPool.type(backend),
      subscription: if(policy, do: Map.drop(policy, ["quota_path"])),
      quota_path_configured: quota_path_configured?(policy),
      owner: get_in(document, ["subscription_owners", backend.id]),
      models: Enum.take(models, 20),
      model_count: length(models),
      remaining_percent: allowance.remaining,
      quota_windows: allowance.windows,
      quota_observed_at: allowance.observed_at,
      pools:
        for(
          pool <- document["intents"] || [],
          is_map(pool["subscription_pool"]),
          Enum.any?(pool["targets"], &(&1["backend"] == backend.id)),
          do: pool["name"]
        )
    }
  end
end
