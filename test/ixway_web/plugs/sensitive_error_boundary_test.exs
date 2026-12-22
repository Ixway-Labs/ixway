defmodule IxwayWeb.Plugs.SensitiveErrorBoundaryTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias IxwayWeb.Plugs.SensitiveErrorBoundary

  @gateway_secret "ixk_test_boundary_sentinel_e82a4"
  @provider_secret "provider_boundary_sentinel_f93b5"
  @telemetry_secret "ixt_test_boundary_sentinel_04c6d"
  @cookie_secret "cookie_boundary_sentinel_15d7e"

  test "returns and logs only a generic credential-free 500" do
    conn =
      conn(:get, "/v1/models")
      |> put_req_header("x-ixway-key", @gateway_secret)
      |> put_req_header("x-api-key", @provider_secret)
      |> put_req_header("authorization", "Bearer " <> @provider_secret)
      |> put_req_header("x-ixway-telemetry-key", @telemetry_secret)
      |> put_req_header("cookie", @cookie_secret)
      |> put_resp_header("set-cookie", @cookie_secret)

    {response, log} =
      with_log(fn ->
        SensitiveErrorBoundary.protect(conn, :gateway, fn ->
          raise "unexpected failure involving #{@gateway_secret}"
        end)
      end)

    assert response.status == 500
    assert get_resp_header(response, "content-type") == ["application/json; charset=utf-8"]

    exposed = response.resp_body <> inspect(response.resp_headers) <> log

    for secret <- [@gateway_secret, @provider_secret, @telemetry_secret, @cookie_secret] do
      refute exposed =~ secret
    end

    assert Jason.decode!(response.resp_body) == %{
             "error" => %{
               "message" => "internal gateway error",
               "type" => "api_error"
             }
           }

    assert log =~ "gateway request failed"
  end

  test "an ixway surface under the gateway boundary gets ixway's envelope" do
    conn =
      conn(:post, "/v1/systemone")
      |> put_req_header("x-ixway-key", @gateway_secret)

    {response, _log} =
      with_log(fn ->
        SensitiveErrorBoundary.protect(conn, :gateway, fn ->
          raise "unexpected failure involving #{@gateway_secret}"
        end)
      end)

    refute response.resp_body =~ @gateway_secret

    assert %{"error" => %{"type" => "api_error", "message" => message}} =
             Jason.decode!(response.resp_body)

    assert message =~ "check the ixway server log"
  end

  test "an Anthropic model route keeps Anthropic's envelope byte for byte" do
    {response, _log} =
      with_log(fn ->
        SensitiveErrorBoundary.protect(conn(:post, "/v1/messages"), :gateway, fn ->
          raise "boom"
        end)
      end)

    assert response.resp_body ==
             ~s({"error":{"message":"internal gateway error","type":"api_error"},"type":"error"})
  end

  test "uses the same sanitized boundary for telemetry credentials" do
    conn =
      conn(:post, "/v1/traces")
      |> put_req_header("authorization", "Bearer " <> @telemetry_secret)

    {response, log} =
      with_log(fn ->
        SensitiveErrorBoundary.protect(conn, :telemetry, fn ->
          throw({:telemetry_failure, @telemetry_secret})
        end)
      end)

    exposed = response.resp_body <> inspect(response.resp_headers) <> log

    refute exposed =~ @telemetry_secret
    assert response.status == 500

    assert %{"error" => %{"type" => "api_error", "message" => message}} =
             Jason.decode!(response.resp_body)

    assert message =~ "nothing was stored"
    assert log =~ "telemetry request failed"
  end

  for kind <- [:error, :throw, :exit] do
    test "nested #{kind} continuations retain the latest connection and sanitize the reason" do
      kind = unquote(kind)
      original = conn(:post, "/v1/messages") |> put_req_header("x-ixway-key", @gateway_secret)

      {response, log} =
        with_log(fn ->
          SensitiveErrorBoundary.protect(original, :gateway, fn ->
            nested_failure(original, kind)
          end)
        end)

      assert response.status == 500
      assert get_resp_header(response, "x-checkpoint") == ["latest"]
      assert get_resp_header(response, "connection") == ["close"]
      assert log =~ "checkpoint failure"
      refute response.resp_body <> inspect(response.resp_headers) <> log =~ @gateway_secret
      refute response.resp_body <> inspect(response.resp_headers) <> log =~ @provider_secret
    end
  end

  defp nested_failure(conn, kind) do
    latest =
      conn
      |> put_resp_header("x-checkpoint", "latest")
      |> delete_req_header("x-ixway-key")
      |> put_req_header("x-api-key", @provider_secret)

    SensitiveErrorBoundary.with_conn(conn, fn ->
      SensitiveErrorBoundary.with_conn(latest, fn -> checkpoint_failure(kind) end)
    end)
  end

  defp checkpoint_failure(:error),
    do: raise("checkpoint failure #{@gateway_secret} #{@provider_secret}")

  defp checkpoint_failure(:throw),
    do: throw({:"checkpoint failure", @gateway_secret, @provider_secret})

  defp checkpoint_failure(:exit),
    do: exit({:"checkpoint failure", @gateway_secret, @provider_secret})
end
