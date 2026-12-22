defmodule IxwayWeb.EconomicsControllerTest do
  @moduledoc """
  `POST /v1/ixway/quotes` refusals name their cause.

  Every rejection the controller could not name used to flatten to
  `422 {"error":{"type":"invalid_request"}}`, so an SDK author sending an
  oversized body, an unknown dialect or too many routing headers got the
  same answer for three different mistakes. A `message` now names the cause,
  and an oversized body is `413 payload_too_large`: the status follows the
  type (ADR-0136, amended 2026-09-26).
  """

  use IxwayWeb.ConnCase, async: false

  alias Ixway.Gateway.Keys

  setup do
    {:ok, _key, token} = Keys.create_key(%{name: "quotes-#{System.unique_integer([:positive])}"})
    %{token: token}
  end

  defp quote_request(token, body) do
    build_conn()
    |> put_req_header("x-ixway-key", token)
    |> put_req_header("content-type", "application/json")
    |> post(~p"/v1/ixway/quotes", Jason.encode!(body))
  end

  defp request,
    do: %{
      "model" => "any",
      "max_tokens" => 8,
      "messages" => [%{"role" => "user", "content" => "x"}]
    }

  test "a body without a request object says so", %{token: token} do
    error = token |> quote_request(%{"dialect" => "anthropic"}) |> json_response(422)

    assert error["error"]["type"] == "invalid_request"
    assert error["error"]["message"] =~ "request"
  end

  test "an unknown dialect is named", %{token: token} do
    error =
      token
      |> quote_request(%{"dialect" => "klingon", "request" => request()})
      |> json_response(422)

    assert error["error"]["type"] == "invalid_request"
    assert error["error"]["message"] =~ "klingon"
    assert error["error"]["message"] =~ "openai_chat"
  end

  test "too many routing headers are named with the limit", %{token: token} do
    headers = Map.new(1..25, &{"x-ixway-session-id-#{&1}", "v"})

    error =
      token
      |> quote_request(%{"headers" => headers, "request" => request()})
      |> json_response(422)

    assert error["error"]["type"] == "invalid_request"
    assert error["error"]["message"] =~ "24"
  end

  test "an oversized body is named with the limit", %{token: token} do
    big =
      Map.put(request(), "messages", [
        %{"role" => "user", "content" => String.duplicate("x", 530_000)}
      ])

    # Too large is its own type and status, not a validation failure.
    error = token |> quote_request(%{"request" => big}) |> json_response(413)

    assert error["error"]["type"] == "payload_too_large"
    assert error["error"]["message"] =~ "512 KiB"
  end

  # docs/api.md names this as the one quote that no longer holds and is not a
  # 409: advice reads the signed claims itself and types a mismatch
  # `invalid_request`, under that type's 422.
  test "compaction advice answers a signed quote for another key 422 invalid_request",
       %{token: token} do
    another_keys_quote =
      IxwayWeb.EconomicsToken.sign(%{
        "key_id" => Ecto.UUID.generate(),
        "route_version" => "any",
        "expires_at" => DateTime.utc_now() |> DateTime.add(30) |> DateTime.to_iso8601()
      })

    error =
      build_conn()
      |> put_req_header("x-ixway-key", token)
      |> put_req_header("content-type", "application/json")
      |> post(~p"/v1/ixway/compaction-advice", Jason.encode!(%{quote: another_keys_quote}))
      |> json_response(422)

    assert error["error"]["type"] == "invalid_request"
    assert error["error"]["message"] =~ "another key"
  end
end
