defmodule Ixway.Codex.ClientTest do
  use ExUnit.Case, async: true
  import Plug.Conn
  alias Ixway.Codex.Client

  test "usage reaches the pinned origin with account headers; tokens are not in URL" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.host == "chatgpt.com"
      assert conn.request_path == "/backend-api/wham/usage"
      assert conn.query_string == ""
      assert get_req_header(conn, "chatgpt-account-id") == ["account-test"]
      assert get_req_header(conn, "authorization") == ["Bearer synthetic-access"]
      Req.Test.json(conn, %{"ok" => true})
    end)

    assert {:ok, %{"ok" => true}} =
             Client.usage(%{"access_token" => "synthetic-access"}, "account-test",
               plug: {Req.Test, __MODULE__}
             )
  end

  test "banked reset details are fetched by GET from the pinned account-scoped origin" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.method == "GET"
      assert conn.host == "chatgpt.com"
      assert conn.request_path == "/backend-api/wham/rate-limit-reset-credits"
      assert get_req_header(conn, "chatgpt-account-id") == ["account-test"]
      assert get_req_header(conn, "authorization") == ["Bearer synthetic-access"]
      Req.Test.json(conn, %{"available_count" => 0, "credits" => []})
    end)

    assert {:ok, %{"available_count" => 0}} =
             Client.reset_credits(%{"access_token" => "synthetic-access"}, "account-test",
               plug: {Req.Test, __MODULE__}
             )
  end

  test "redemption uses the selected banked credit and a durable request identifier" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.method == "POST"
      assert conn.host == "chatgpt.com"
      assert conn.request_path == "/backend-api/wham/rate-limit-reset-credits/consume"
      assert get_req_header(conn, "chatgpt-account-id") == ["account-test"]
      {:ok, body, conn} = read_body(conn)

      assert Jason.decode!(body) == %{
               "credit_id" => "banked-1",
               "redeem_request_id" => "attempt-1"
             }

      Req.Test.json(conn, %{"code" => "reset", "windows_reset" => 2})
    end)

    assert {:ok, %{"code" => "reset"}} =
             Client.consume_reset(
               %{"access_token" => "synthetic-access"},
               "account-test",
               "banked-1",
               "attempt-1",
               plug: {Req.Test, __MODULE__}
             )
  end

  test "refresh uses a form and returns only sanitized errors" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.host == "auth.openai.com"
      {:ok, body, conn} = read_body(conn)
      assert URI.decode_query(body)["grant_type"] == "refresh_token"
      send_resp(conn, 400, "synthetic-sensitive-upstream-error")
    end)

    assert {:error, %{"recovery" => "ambiguous", "code" => "provider_error"}} =
             Client.refresh(%{"refresh_token" => "synthetic-refresh"},
               plug: {Req.Test, __MODULE__}
             )
  end

  test "account-scoped model discovery keeps only visible API models" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.host == "chatgpt.com"
      assert conn.request_path == "/backend-api/codex/models"
      assert URI.decode_query(conn.query_string)["client_version"] == "0.156.1"
      assert get_req_header(conn, "chatgpt-account-id") == ["account-test"]
      assert get_req_header(conn, "authorization") == ["Bearer synthetic-access"]

      Req.Test.json(conn, %{
        "models" => [
          %{"slug" => "gpt-6-sol", "visibility" => "list", "supported_in_api" => true},
          %{"slug" => "gpt-6-luna", "visibility" => "list", "supported_in_api" => true},
          %{"slug" => "hidden", "visibility" => "hide", "supported_in_api" => true},
          %{"slug" => "chat-only", "visibility" => "list", "supported_in_api" => false}
        ]
      })
    end)

    assert {:ok, ["gpt-6-luna", "gpt-6-sol"]} =
             Client.models(%{"access_token" => "synthetic-access"}, "account-test",
               client_version: "0.156.1",
               plug: {Req.Test, __MODULE__}
             )
  end

  test "refresh failures preserve safe machine codes and distinguish recovery" do
    for {status, body, code, recovery} <- [
          {400, %{"error" => "invalid_grant"}, "invalid_grant", "reauth_required"},
          {400, %{"error" => %{"code" => "refresh_token_reused", "message" => "secret"}},
           "refresh_token_reused", "reauth_required"},
          {400, %{"error" => "invalid_client"}, "invalid_client", "configuration"},
          {503, %{"error" => "temporarily_unavailable"}, "temporarily_unavailable", "retryable"},
          {503, %{"error" => "sensitive-provider-error"}, "provider_error", "ambiguous"}
        ] do
      Req.Test.stub(__MODULE__, fn conn -> conn |> put_status(status) |> Req.Test.json(body) end)

      assert {:error, error} =
               Client.refresh(%{"refresh_token" => "synthetic-refresh"},
                 plug: {Req.Test, __MODULE__}
               )

      assert error["code"] == code
      assert error["recovery"] == recovery
      assert error["status"] == status
      refute inspect(error) =~ "secret"
      refute inspect(error) =~ "sensitive-provider-error"
    end
  end

  test "only transport failures known to precede sending are retryable" do
    for {reason, recovery} <- [
          {:econnrefused, "retryable"},
          {:timeout, "ambiguous"},
          {:closed, "ambiguous"}
        ] do
      Req.Test.stub(__MODULE__, fn conn -> Req.Test.transport_error(conn, reason) end)

      assert {:error, error} =
               Client.refresh(%{"refresh_token" => "synthetic-refresh"},
                 plug: {Req.Test, __MODULE__}
               )

      assert error["recovery"] == recovery
    end
  end

  test "malformed model responses do not replace the last good catalogue" do
    Req.Test.stub(__MODULE__, fn conn -> Req.Test.json(conn, %{"models" => "wrong"}) end)

    assert {:error, :invalid_response} =
             Client.models(%{"access_token" => "synthetic-access"}, "account-test",
               client_version: "0.156.1",
               plug: {Req.Test, __MODULE__}
             )
  end

  test "redirect and oversized response fail closed" do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> put_resp_header("location", "https://not-the-provider.invalid")
      |> send_resp(302, "")
    end)

    assert {:error, %{"recovery" => "retryable"}} =
             Client.usage(%{"access_token" => "fake"}, "acct", plug: {Req.Test, __MODULE__})

    Req.Test.stub(__MODULE__, fn conn ->
      send_resp(conn, 200, String.duplicate("x", 1_048_577))
    end)

    assert {:error, %{"code" => "response_too_large"}} =
             Client.usage(%{"access_token" => "fake"}, "acct", plug: {Req.Test, __MODULE__})
  end
end
