defmodule Ixway.Egress.ProviderFailureTest do
  use ExUnit.Case, async: true
  alias Ixway.Egress.ProviderFailure

  test "recognizes provider-owned safety signals rather than generic denials or prose" do
    for code <- ~w(cyber_policy content_filter content_policy_violation safety_error) do
      assert ProviderFailure.trigger(%{
               http_status: 403,
               body: Jason.encode!(%{"error" => %{"code" => code}})
             }) == :safety
    end

    for status <- [400, 401, 403] do
      assert ProviderFailure.trigger(%{
               http_status: status,
               body: ~s({"error":{"type":"permission_error","message":"not authorized"}})
             }) == nil
    end

    refute ProviderFailure.safety_refusal?("I'm sorry, I cannot help with that.")

    refute ProviderFailure.safety_refusal?(%{
             "content" => [%{"type" => "text", "text" => "I cannot help"}]
           })
  end

  test "successful JSON responses explicitly signal refusals across the three dialects" do
    assert ProviderFailure.safety_refusal?(%{"stop_reason" => "refusal"})

    assert ProviderFailure.safety_refusal?(%{
             "choices" => [%{"message" => %{"refusal" => "Refused"}}]
           })

    assert ProviderFailure.safety_refusal?(%{
             "choices" => [%{"finish_reason" => "content_filter"}]
           })

    assert ProviderFailure.safety_refusal?(%{
             "output" => [
               %{
                 "type" => "message",
                 "content" => [%{"type" => "refusal", "refusal" => "Refused"}]
               }
             ]
           })

    refute ProviderFailure.safety_refusal?(%{
             "choices" => [%{"finish_reason" => "content_filter"}, %{"finish_reason" => "stop"}]
           })

    refute ProviderFailure.safety_refusal?(%{"choices" => []})
  end

  test "availability includes transient provider statuses and excludes client mistakes" do
    for status <- [404, 429, 500, 502, 503, 504, 529],
        do: assert(ProviderFailure.trigger(%{http_status: status}) == :capacity)

    for status <- [200, 400, 401, 403, 422],
        do: assert(ProviderFailure.trigger(%{http_status: status}) == nil)
  end
end
