defmodule IxwayWeb.Configure.SubscriptionOwnerChange do
  @moduledoc "Connection ownership and reserve, staged in Configure's shared review."
  @behaviour IxwayWeb.Configure.ReviewObject
  alias Ixway.Operator.SubscriptionPools

  @impl true
  def review_entry(%{payload: %{backend: id, before: before, policy: policy}}) do
    %{
      label: "Subscription owner · " <> id,
      scope: "Instance",
      before: describe(before),
      after: describe(policy),
      consequences: [
        "Applies through every pool and direct model route using this connection.",
        "Only this person's authenticated personal keys may consume the reserved allowance. Unknown quota refuses sharing when a reserve is set.",
        "This is an admission threshold, not a guaranteed allocation; in-flight and external work can cross it."
      ]
    }
  end

  defp describe(nil), do: "No owner reserve"

  defp describe(policy),
    do: "#{policy["user_id"]} · #{policy["reserve_percent"]}% remaining · #{policy["window"]}"

  @impl true
  def commit(scope, %{payload: %{backend: id, policy: policy}, revision: revision}),
    do: SubscriptionPools.put_owner(scope, id, policy, revision)
end
