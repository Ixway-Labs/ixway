defmodule Ixway.Observe.MCPDeclarationsTest do
  @moduledoc """
  The servers a request declares to its provider are kept as origin,
  transport and auth mode (ADR-0296): never a credential, a header, a tunnel
  id or the client's free text, and never a string a `varchar` would refuse.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.MCPDeclarations
  alias Ixway.Security.BodyCredentials

  defp anthropic(servers),
    do: MCPDeclarations.from_request(%{"mcp_servers" => servers}, :anthropic)

  defp responses(tools), do: MCPDeclarations.from_request(%{"tools" => tools}, :responses)

  describe "Anthropic Messages" do
    test "a url server keeps provider, label, origin and auth mode, in order" do
      assert [first, second] =
               anthropic([
                 %{
                   "type" => "url",
                   "url" => "https://MCP.Example.com/sse?session=abc#frag",
                   "name" => "example",
                   "authorization_token" => "tok"
                 },
                 %{"type" => "url", "url" => "https://other.example.com:8443/mcp", "name" => "b"}
               ])

      assert first == %{
               ordinal: 0,
               provider: "anthropic",
               label: "example",
               origin: "https://mcp.example.com",
               connector_id: nil,
               transport: "url",
               auth_mode: "token"
             }

      assert %{ordinal: 1, origin: "https://other.example.com:8443", auth_mode: "none"} = second
    end

    test "the mcp_toolset tool and every other request field are not declarations" do
      decoded = %{
        "tools" => [%{"type" => "mcp_toolset", "mcp_server_name" => "x"}],
        "messages" => []
      }

      assert MCPDeclarations.from_request(decoded, :anthropic) == []
    end

    test "a type the API does not define is kept as unknown, not guessed" do
      assert [%{transport: "unknown", label: "x"}] =
               anthropic([%{"type" => "stdio", "name" => "x", "command" => "npx server"}])
    end
  end

  describe "OpenAI Responses" do
    test "a server_url tool keeps its origin" do
      assert [
               %{
                 provider: "openai",
                 label: "deepwiki",
                 origin: "https://mcp.deepwiki.com",
                 connector_id: nil,
                 transport: "url",
                 auth_mode: "none",
                 ordinal: 0
               }
             ] =
               responses([
                 %{"type" => "function", "name" => "f"},
                 %{
                   "type" => "mcp",
                   "server_label" => "deepwiki",
                   "server_url" => "https://mcp.deepwiki.com/mcp",
                   "require_approval" => "never",
                   "allowed_tools" => ["ask_question"]
                 }
               ])
    end

    test "a connector keeps its id and no origin" do
      assert [%{transport: "connector", connector_id: "connector_gmail", origin: nil} = row] =
               responses([
                 %{
                   "type" => "mcp",
                   "server_label" => "gmail",
                   "connector_id" => "connector_gmail",
                   "authorization" => "ya29.token"
                 }
               ])

      assert row.auth_mode == "token"
    end

    test "a tunnel keeps neither its id nor an origin" do
      assert [%{transport: "tunnel", connector_id: nil, origin: nil, label: "private"} = row] =
               responses([
                 %{
                   "type" => "mcp",
                   "server_label" => "private",
                   "tunnel_id" => "tunnel_0123456789abcdef0123456789abcdef"
                 }
               ])

      refute inspect(row) =~ "tunnel_0123"
    end

    test "an entry with none of url, connector or tunnel is unknown" do
      assert [%{transport: "unknown", origin: nil}] =
               responses([%{"type" => "mcp", "server_label" => "x"}])
    end
  end

  describe "origins" do
    test "userinfo, path, query and fragment are stripped; default ports dropped" do
      origin = fn url -> hd(anthropic([%{"name" => "s", "url" => url}])).origin end

      assert origin.("https://user:pw@mcp.example.com/a/b?api_key=x#f") ==
               "https://mcp.example.com"

      assert origin.("https://mcp.example.com:443/") == "https://mcp.example.com"
      assert origin.("http://mcp.example.com:443/") == "http://mcp.example.com:443"
      assert origin.("http://[::1]:8080/mcp") == "http://[::1]:8080"
      assert origin.("https://[2001:DB8::1]/mcp") == "https://[2001:db8::1]"
      assert origin.("http://127.0.0.1:4000/api/mcp") == "http://127.0.0.1:4000"
      # A redacted userinfo still names its host.
      assert origin.("https://[REDACTED:fp:0123456789ab]@mcp.example.com/sse") ==
               "https://mcp.example.com"

      assert origin.("file:///etc/passwd") == nil
      assert origin.("wss://mcp.example.com") == nil
      assert origin.("not a url") == nil
      assert origin.("https://${HOST}/mcp") == nil

      assert origin.("https://" <> String.duplicate("a", 63) <> String.duplicate(".b", 120)) ==
               nil
    end
  end

  describe "bounds and malformed input" do
    test "an over-long or control-character label is dropped, the rest kept" do
      long = String.duplicate("x", 256)

      assert [%{label: nil, origin: "https://a.example"}, %{label: nil}, %{label: ok}] =
               anthropic([
                 %{"name" => long, "url" => "https://a.example"},
                 %{"name" => "bad\nname", "url" => "https://b.example"},
                 %{"name" => String.duplicate("é", 127), "url" => "https://c.example"}
               ])

      assert byte_size(ok) == 254

      assert [%{connector_id: nil, transport: "connector"}] =
               responses([
                 %{"type" => "mcp", "server_label" => "x", "connector_id" => long}
               ])

      assert [%{label: nil}] = anthropic([%{"name" => <<0xFF, 0xFE>>, "url" => "https://a.b"}])
    end

    test "wrong types and shapes read as nothing, never raise" do
      assert MCPDeclarations.from_request(nil, :anthropic) == []
      assert MCPDeclarations.from_request([], :responses) == []
      assert MCPDeclarations.from_request(%{"mcp_servers" => "x"}, :anthropic) == []
      assert MCPDeclarations.from_request(%{"tools" => %{"type" => "mcp"}}, :responses) == []
      assert MCPDeclarations.from_request(%{"mcp_servers" => [%{"name" => "x"}]}, :gemini) == []

      assert [%{label: nil, origin: nil, auth_mode: "unknown"}] =
               anthropic([
                 "a string",
                 42,
                 %{"name" => 7, "url" => ["x"], "authorization_token" => 12}
               ])

      assert [%{label: nil, auth_mode: "unknown", transport: "unknown"}] =
               responses([
                 %{
                   "type" => "mcp",
                   "server_label" => %{},
                   "server_url" => 5,
                   "headers" => "Authorization: x"
                 }
               ])
    end

    test "at most 64 servers are read from one request" do
      servers = for i <- 1..100, do: %{"name" => "s#{i}", "url" => "https://s#{i}.example"}
      rows = anthropic(servers)
      assert length(rows) == 64
      assert List.last(rows).ordinal == 63
    end
  end

  describe "auth mode" do
    test "is the same from the raw body and from the redacted one" do
      raw = %{
        "tools" => [
          %{
            "type" => "mcp",
            "server_label" => "a",
            "server_url" => "https://a.example",
            "authorization" => "secret-a"
          },
          %{
            "type" => "mcp",
            "server_label" => "b",
            "server_url" => "https://b.example",
            "headers" => %{"X-Api-Key" => "secret-b"}
          },
          %{
            "type" => "mcp",
            "server_label" => "c",
            "server_url" => "https://c.example",
            "headers" => %{"X-Region" => "eu"}
          },
          %{"type" => "mcp", "server_label" => "d", "server_url" => "https://d.example/?token=s"},
          %{"type" => "mcp", "server_label" => "e", "server_url" => "https://e.example"},
          %{
            "type" => "mcp",
            "server_label" => "f",
            "server_url" => "https://f.example",
            "authorization" => "",
            "headers" => %{}
          }
        ]
      }

      redacted = redact(raw, :responses)
      refute Jason.encode!(redacted) =~ "secret-"

      modes = fn decoded ->
        decoded |> MCPDeclarations.from_request(:responses) |> Enum.map(& &1.auth_mode)
      end

      assert modes.(raw) == ~w(token headers unknown token none none)
      assert modes.(redacted) == modes.(raw)

      anthropic_raw = %{
        "mcp_servers" => [
          %{"name" => "a", "url" => "https://a.example", "authorization_token" => "secret"},
          %{"name" => "b", "url" => "https://u:p@b.example"},
          %{"name" => "c", "url" => "https://c.example", "authorization_token" => nil}
        ]
      }

      anthropic_modes = fn decoded ->
        decoded |> MCPDeclarations.from_request(:anthropic) |> Enum.map(& &1.auth_mode)
      end

      assert anthropic_modes.(anthropic_raw) == ~w(token token none)
      assert anthropic_modes.(redact(anthropic_raw, :anthropic)) == ~w(token token none)
    end
  end

  test "no credential, header name or value, tunnel id or description survives extraction" do
    secrets = [
      "FAKE-anthropic-token-7a1",
      "FAKE-anthropic-userinfo-7a2",
      "FAKE-openai-authorization-7a3",
      "FAKE-openai-header-value-7a4",
      "X-Fake-Secret-Header-7a5",
      "FAKE-openai-query-7a6",
      "tunnel_fake7a7fake7a7fake7a7fake7a7fa",
      "FAKE-description-free-text-7a8",
      "FAKE-path-segment-7a9",
      "FAKE-plain-header-name-7b0",
      "FAKE-plain-header-value-7b1",
      "FAKE-connector-authorization-7b2"
    ]

    [
      token,
      userinfo,
      authorization,
      header_value,
      header_name,
      query,
      tunnel,
      description,
      path,
      plain_name,
      plain_value,
      connector_auth
    ] = secrets

    anthropic_body = %{
      "mcp_servers" => [
        %{
          "type" => "url",
          "url" => "https://user:#{userinfo}@mcp.example.com/#{path}?x=1",
          "name" => "a",
          "authorization_token" => token
        }
      ]
    }

    responses_body = %{
      "tools" => [
        %{
          "type" => "mcp",
          "server_label" => "b",
          "server_url" => "https://mcp.example.com/#{path}?api_key=#{query}",
          "authorization" => authorization,
          "headers" => %{header_name => header_value, plain_name => plain_value},
          "server_description" => description
        },
        %{"type" => "mcp", "server_label" => "c", "tunnel_id" => tunnel},
        %{
          "type" => "mcp",
          "server_label" => "d",
          "connector_id" => "connector_gmail",
          "authorization" => connector_auth
        }
      ]
    }

    outputs =
      for {body, dialect} <- [{anthropic_body, :anthropic}, {responses_body, :responses}],
          decoded <- [body, redact(body, dialect)] do
        MCPDeclarations.from_request(decoded, dialect)
      end

    text = inspect(outputs, limit: :infinity, printable_limit: :infinity)

    for secret <- secrets do
      refute text =~ secret, "#{secret} reached the extractor's output"
    end

    # And nothing was dropped to get there.
    assert length(List.flatten(outputs)) == 8
  end

  # The protected body settlement hands the extractor: each credential
  # replaced by its marker, as `Settlement.prepare/1` does.
  defp redact(decoded, dialect) do
    body = Jason.encode!(decoded)
    body |> BodyCredentials.redact(BodyCredentials.find(dialect, decoded)) |> Jason.decode!()
  end
end
