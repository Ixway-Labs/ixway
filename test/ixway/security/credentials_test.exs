defmodule Ixway.Security.CredentialsTest do
  use ExUnit.Case, async: false

  alias Ixway.Security.Credentials

  @sentinels %{
    "x-ixway-key" => "ixk_test_gateway_sentinel_71b37",
    "x-api-key" => "provider_test_sentinel_82c48",
    "x-goog-api-key" => "google_test_sentinel_123456",
    "api-key" => "azure_test_sentinel_234567",
    "xi-api-key" => "elevenlabs_test_sentinel_345678",
    "authorization" => "Bearer bearer_test_sentinel_93d59",
    "x-ixway-telemetry-key" => "ixt_test_telemetry_sentinel_a4e60",
    "cookie" => "session_test_sentinel_b5f71",
    "set-cookie" => "response_session_test_sentinel_c6082",
    "cf-access-client-secret" => "cf_access_test_sentinel_d1a2b3",
    "cf-access-jwt-assertion" => "cf_jwt_test_sentinel_e2b3c4",
    "x-amz-security-token" => "aws_session_test_sentinel_f3c4d5",
    "x-goog-iap-jwt-assertion" => "iap_jwt_test_sentinel_a4d5e6"
  }

  test "redacts fixed and configured credential headers and their values" do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "configured-secret",
          provider: :google_vertex,
          auth: :provider,
          provider_options: [
            req_http_options: [
              headers: [{"x-provider-credential", "configured_test_sentinel_d7193"}]
            ]
          ]
        }
      ]
    )

    on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway, original) end)

    headers =
      Map.to_list(@sentinels) ++ [{"x-provider-credential", "configured_test_sentinel_d7193"}]

    redacted = Credentials.redact_headers(headers, &fingerprint/1)
    rendered = inspect(redacted)

    Enum.each(Map.values(@sentinels), &refute(rendered =~ &1))
    refute rendered =~ "configured_test_sentinel_d7193"
    assert Enum.all?(redacted, fn {_name, value} -> String.starts_with?(value, "<fp:") end)
  end

  test "redacts credentials recursively from structured error details" do
    secrets = Map.values(@sentinels)
    [first | _rest] = secrets

    error = %{
      "message" => "failed with #{first}",
      "nested" => [%{"authorization" => Enum.at(secrets, 2)}]
    }

    rendered = error |> Credentials.redact_term(secrets) |> inspect()

    Enum.each(secrets, &refute(rendered =~ &1))
    assert rendered =~ "[REDACTED]"
  end

  test "bare platform API keys are redacted without an accompanying header or known-secret list" do
    token = "ixa_" <> String.duplicate("A", 43)

    assert Credentials.redact_text("Provider echoed #{token}.", []) ==
             "Provider echoed [REDACTED]."

    assert Credentials.redact_term(%{"details" => [%{"credential" => token}]}, []) ==
             %{"details" => [%{"credential" => "[REDACTED]"}]}

    assert Credentials.redact_text("The ixa_example prefix denotes a platform API key.", []) ==
             "The ixa_example prefix denotes a platform API key."
  end

  defp fingerprint(value) do
    "<fp:" <>
      (:sha256 |> :crypto.hash(value) |> Base.encode16(case: :lower) |> binary_part(0, 12)) <> ">"
  end
end
