defmodule Ixway.AuthorityFixtures do
  @moduledoc false
  alias Ixway.Management.{Authority, Canonical}
  import Ixway.ManagementFixtures

  def payload_fixture(f, bindings, overrides \\ %{}) do
    {:ok, challenge} = Authority.challenge(assertion(f, %{"scope" => ["authority:write"]}))
    now = System.system_time(:millisecond)

    challenge
    |> Map.delete("max_validity_ms")
    |> Map.merge(%{
      "operation_id" => Ecto.UUID.generate(),
      "revision" => 1,
      "issued_at_ms" => now,
      "expires_at_ms" => now + 55_000,
      "security_eligible" => true,
      "inference_allowed" => true,
      "principals" => Enum.map(bindings, &principal/1)
    })
    |> Map.merge(overrides)
  end

  def principal(binding) do
    %{
      "directory_id" => binding["directory_id"],
      "binding_revision" => 1,
      "membership_generation" => 1,
      "session_epoch" => 1,
      "eligible" => true
    }
  end

  def signed(f, payload, kind \\ "authority.publish") do
    assertion(f, %{
      "scope" => ["authority:write"],
      "operation" => kind,
      "jti" => payload["operation_id"],
      "request_sha256" => Base.encode16(Canonical.digest(payload), case: :lower)
    })
  end

  def publish_fixture(f, bindings, overrides \\ %{}) do
    payload = payload_fixture(f, bindings, overrides)
    {:ok, _} = Authority.publish(signed(f, payload), payload)
    payload
  end
end
