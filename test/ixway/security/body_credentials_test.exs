defmodule Ixway.Security.BodyCredentialsTest do
  use ExUnit.Case, async: true

  alias Ixway.Security.BodyCredentials

  @token "FAKE-body-credential-token-0001"

  defp marker(value), do: "[REDACTED:fp:" <> Ixway.Observe.credential_fingerprint(value) <> "]"

  defp redact(dialect, body) do
    found = body |> Jason.decode!() |> then(&BodyCredentials.find(dialect, &1))
    BodyCredentials.redact(body, found)
  end

  test "only the declared value changes; every other byte is the client's" do
    # Spacing and key order no encoder of ours would produce.
    body =
      ~s({ "model":"m",  "mcp_servers": [ {"name":"s", "authorization_token" : "#{@token}",) <>
        ~s("type":"url","url":"https://mcp.example.test/sse"} ], "messages":[]})

    assert redact(:anthropic, body) == String.replace(body, @token, marker(@token))
  end

  test "a value escaped unusually is still found, at the cost of the serialization" do
    token = "FAKE/slashed/token-0002"
    body = ~s({"mcp_servers":[{"authorization_token":"FAKE\\/slashed\\/token-0002"}]})
    assert Jason.decode!(body)["mcp_servers"] |> hd() |> Map.get("authorization_token") == token

    stored = redact(:anthropic, body)
    refute stored =~ "slashed"
    assert Jason.decode!(stored)["mcp_servers"] == [%{"authorization_token" => marker(token)}]

    unicode = ~s({"mcp_servers":[{"authorization_token":"FAKE\\u002dtoken-0003"}]})
    refute redact(:anthropic, unicode) =~ "token-0003"
  end

  test "a body that does not restate the credential is returned untouched" do
    found =
      BodyCredentials.find(:anthropic, %{"mcp_servers" => [%{"authorization_token" => @token}]})

    response = ~s({"content":[ {"type":"text","text":"ok"} ]})
    stream = "event: ping\ndata: {\"type\":\"ping\"}\n\n"

    assert BodyCredentials.redact(response, found) == response
    assert BodyCredentials.redact(stream, found) == stream
    assert BodyCredentials.redact(nil, found) == nil
  end

  test "a streamed body is redacted event by event, as bytes" do
    found = [{@token, marker(@token)}]
    stream = ~s(data: {"tools":[{"authorization":"#{@token}"}]}\n\n)
    assert BodyCredentials.redact(stream, found) == String.replace(stream, @token, marker(@token))
  end

  test "Responses mcp tools: authorization and credential-named headers, not other headers or tools" do
    decoded = %{
      "tools" => [
        %{
          "type" => "mcp",
          "server_url" => "https://mcp.example.test/mcp",
          "authorization" => "FAKE-oauth-0004",
          "headers" => %{
            "X-Api-Key" => "FAKE-api-key-0005",
            "X-Session-Token" => "FAKE-session-0006",
            "X-Region" => "eu-west"
          }
        },
        %{"type" => "function", "name" => "f", "authorization" => "not-an-mcp-field"}
      ]
    }

    found = BodyCredentials.find(:responses, decoded)

    assert Enum.sort(BodyCredentials.secrets(found)) ==
             ["FAKE-api-key-0005", "FAKE-oauth-0004", "FAKE-session-0006"]

    # Not declared for another dialect.
    assert BodyCredentials.find(:openai_chat, decoded) == []
    assert BodyCredentials.find(:anthropic, decoded) == []
    assert BodyCredentials.find(:responses, nil) == []
  end

  test "a URL keeps its host and path; only userinfo and credential-named query values go" do
    url = "https://alice:FAKE-pass-0007@mcp.example.test/v1/sse?token=FAKE-q-0008&region=eu"
    [{^url, stored}] = BodyCredentials.find(:anthropic, %{"mcp_servers" => [%{"url" => url}]})

    assert stored ==
             "https://#{marker("alice:FAKE-pass-0007")}@mcp.example.test/v1/sse?token=#{marker("FAKE-q-0008")}&region=eu"

    plain = "https://mcp.example.test/v1/sse?region=eu"
    assert BodyCredentials.find(:anthropic, %{"mcp_servers" => [%{"url" => plain}]}) == []
    assert BodyCredentials.find(:anthropic, %{"mcp_servers" => [%{"url" => "not a url"}]}) == []
  end

  test "a value the generic pass already redacted is left as it is" do
    decoded = %{
      "tools" => [%{"type" => "mcp", "headers" => %{"Authorization" => "Bearer [REDACTED]"}}]
    }

    assert BodyCredentials.find(:responses, decoded) == []
  end

  test "the replacement is a pure function of the value" do
    decoded = %{"mcp_servers" => [%{"authorization_token" => @token}]}
    assert BodyCredentials.find(:anthropic, decoded) == BodyCredentials.find(:anthropic, decoded)
    assert [{@token, marker}] = BodyCredentials.find(:anthropic, decoded)
    assert marker == marker(@token)
  end

  test "a stored capture is protected by its stored dialect label" do
    request = ~s({"tools":[{"type":"mcp","authorization":"#{@token}"}],"input":"hi"})
    response = ~s({"tools":[{"type":"mcp","authorization":"#{@token}"}]})

    assert {stored_request, stored_response} =
             BodyCredentials.protect("responses", request, response)

    refute stored_request =~ @token
    refute stored_response =~ @token

    # Not a declared dialect, not JSON, or no body: unchanged.
    assert BodyCredentials.protect("openai_chat", request, response) == {request, response}
    assert BodyCredentials.protect("no_such_dialect", request, nil) == {request, nil}
    assert BodyCredentials.protect("responses", "not json", response) == {"not json", response}
    assert BodyCredentials.protect("responses", nil, response) == {nil, response}
  end
end
