defmodule Ixway.Admin.Operations.SubscriptionPolicy do
  @moduledoc "Typed, credential-free subscription policy shared by provider plan operations."
  alias Ixway.Gateway.Subscription

  @doc "A complete replacement policy; omitted fields take the gateway's defaults."
  @spec schema() :: map()
  def schema do
    %{
      "type" => ["object", "null"],
      "additionalProperties" => false,
      "description" =>
        "Replace the subscription policy, using defaults for omitted fields; null removes it. " <>
          "Omit subscription to keep the saved policy. Never include a credential. " <>
          "Subscription connections require a server-side API credential; managed Codex accounts use the existing browser import flow. " <>
          "owner_id identifies a shared provider allowance, not an Ixway person; " <>
          "subscription.owner.put assigns the Ixway owner and reserve.",
      "properties" => %{
        "quota" => %{"type" => "string", "enum" => ~w(required optional)},
        "adapter" => %{"type" => "string", "enum" => ~w(push json zai)},
        "quota_path" => %{"type" => ["string", "null"], "maxLength" => 1024},
        "foreground_reserve_percent" => %{
          "type" => "number",
          "minimum" => 0,
          "exclusiveMaximum" => 100
        },
        "marginal_usd_per_request" => planning_cost("Declared planning cost per request in USD"),
        "scarcity_usd_per_request" =>
          planning_cost("Additional planning cost in USD at full allowance usage"),
        "paused" => %{"type" => "boolean"},
        "model_selection" => %{
          "type" => "string",
          "enum" => ~w(all selected),
          "description" =>
            "All follows account model discovery, including new models. Selected keeps the explicit model list."
        },
        "owner_id" => text_schema(128, true),
        "pool_id" => text_schema(128),
        "subscription_type" => text_schema(128),
        "plan" => text_schema(128),
        "label" => text_schema(80, true)
      }
    }
  end

  defp planning_cost(description),
    do: %{
      "type" => ["number", "null"],
      "minimum" => 0,
      "maximum" => 100_000,
      "description" => description
    }

  defp text_schema(max, nullable \\ false),
    do: %{
      "type" => if(nullable, do: ["string", "null"], else: "string"),
      "minLength" => 1,
      "maxLength" => max
    }

  @doc "Validates a subscription policy and selects the JSON adapter for an explicit quota path."
  @spec cast(value :: term()) :: {:ok, map() | nil} | {:error, String.t()}
  def cast(value) do
    policy = Subscription.validate!(value)

    if policy && policy["quota_path"],
      do: Subscription.validate!(Map.put(policy, "adapter", "json"))

    {:ok, policy}
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  @doc "Copies a cast policy to the existing checked connection writer's form contract."
  @spec form(params :: map()) :: map()
  def form(params) do
    case Map.fetch(params, "subscription") do
      {:ok, policy} -> %{"subscription_policy" => policy}
      :error -> %{}
    end
  end

  @doc "Renders the policy for review or indicates the absence of a subscription."
  @spec text(policy :: map() | nil) :: String.t()
  def text(nil), do: "Not a subscription connection"
  def text(policy), do: Jason.encode!(policy)
end
