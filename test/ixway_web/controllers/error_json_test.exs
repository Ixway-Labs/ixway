defmodule IxwayWeb.ErrorJSONTest do
  @moduledoc """
  What Phoenix renders when an exception escapes on a JSON request. Every
  machine path is marked JSON before anything can fail, so this is the body a
  client gets in place of an HTML page — and it has to be one the client
  parses (ADR-0136): ixway's envelope on its own surfaces, the vendor's shape
  on a provider-dialect path.
  """

  use IxwayWeb.ConnCase, async: false

  alias IxwayWeb.ErrorJSON

  defp render_for(path, status, reason \\ nil) do
    ErrorJSON.render("#{status}.json", %{
      conn: Plug.Test.conn(:post, path),
      status: status,
      reason: reason
    })
  end

  test "an ixway surface gets the envelope, typed by status" do
    assert %{"error" => %{"type" => "not_found", "message" => message}} =
             render_for("/api/admin/nope", 404)

    assert is_binary(message)

    assert %{"error" => %{"type" => "api_error"}} = render_for("/v1/ixway/quotes", 500)

    # A 400 is a body that could not be read; `invalid_request` is the 422
    # a readable one that failed validation answers with.
    assert %{"error" => %{"type" => "malformed_request"}} =
             render_for("/api/telemetry/outcomes", 400)
  end

  test "every status it types is the status that type is answered under" do
    for status <- [400, 401, 403, 404, 405, 406, 408, 409, 413, 414, 415, 422, 429, 500, 503] do
      %{"error" => %{"type" => type}} = render_for("/api/admin/keys", status)
      assert IxwayWeb.ErrorEnvelope.status(type) == status, "#{status} rendered as #{type}"
    end
  end

  test "a client-caused exception is named in the message, never echoed" do
    parse_error = %Plug.Parsers.ParseError{exception: %Jason.DecodeError{data: "ixk_secret{"}}

    assert %{"error" => %{"type" => "malformed_request", "message" => message}} =
             render_for("/api/admin/keys", 400, parse_error)

    assert message =~ "not valid JSON"
    refute message =~ "ixk_secret"
  end

  test "an unrouted admin path names the method and path it was sent to" do
    conn = Plug.Test.conn(:get, "/api/admin/nope")
    reason = %Phoenix.Router.NoRouteError{conn: conn, router: IxwayWeb.Router}

    assert %{"error" => %{"type" => "not_found", "message" => message}} =
             ErrorJSON.render("404.json", %{conn: conn, status: 404, reason: reason})

    assert message =~ "GET /api/admin/nope"
  end

  test "a provider-dialect path keeps its vendor's shape" do
    assert %{"type" => "error", "error" => %{"type" => "api_error"}} =
             render_for("/v1/messages", 500)

    openai = render_for("/v1/chat/completions", 500)
    assert %{"error" => %{"type" => "api_error"}} = openai
    refute Map.has_key?(openai, "type")

    assert %{"error" => %{"type" => "not_found_error"}} = render_for("/v1/responses", 404)
  end

  test "without a conn it still answers the envelope" do
    assert ErrorJSON.render("404.json", %{}) == %{
             "error" => %{
               "type" => "not_found",
               "message" =>
                 "Nothing is served at this address. Check the path against the API reference."
             }
           }
  end

  test "an admin request whose JSON does not parse is answered JSON end to end", %{conn: conn} do
    # The body is parsed only after authentication, so this caller is authentic.
    original = Application.get_env(:ixway, :admin_api_token)
    Application.put_env(:ixway, :admin_api_token, "error-json-admin-token")

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, :admin_api_token, original),
        else: Application.delete_env(:ixway, :admin_api_token)
    end)

    # curl sends `Accept: */*`, which used to negotiate Phoenix's HTML page.
    conn =
      conn
      |> put_req_header("accept", "*/*")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer error-json-admin-token")

    {400, headers, body} =
      assert_error_sent(400, fn -> post(conn, "/api/admin/keys", "{not json") end)

    assert {"content-type", "application/json; charset=utf-8"} in headers

    assert %{"error" => %{"type" => "malformed_request", "message" => message}} =
             Jason.decode!(body)

    assert message =~ "not valid JSON"
  end
end
