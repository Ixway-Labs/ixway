defmodule Ixway.Egress.ResponseHeadersTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias Ixway.Egress.Passthrough

  defp relay(headers), do: Passthrough.copy_response_headers(conn(:get, "/"), headers)

  test "origin-scoped upstream headers never reach the client" do
    conn =
      relay([
        {"Set-Cookie", "sid=abc; Path=/"},
        {"set-cookie2", "sid=abc"},
        {"Access-Control-Allow-Origin", "*"},
        {"access-control-allow-credentials", "true"},
        {"Content-Security-Policy", "default-src *"},
        {"content-security-policy-report-only", "default-src *"}
      ])

    for name <- ~w(set-cookie set-cookie2 access-control-allow-origin
                   access-control-allow-credentials
                   content-security-policy-report-only) do
      assert get_resp_header(conn, name) == [], name
    end
  end

  test "every relayed response is nosniff, whatever the upstream said" do
    assert get_resp_header(relay([]), "x-content-type-options") == ["nosniff"]

    assert get_resp_header(relay([{"X-Content-Type-Options", "sniff"}]), "x-content-type-options") ==
             ["nosniff"]
  end

  test "every relayed response carries a fixed sandboxing CSP, never the upstream's" do
    csp = "default-src 'none'; sandbox"
    assert get_resp_header(relay([]), "content-security-policy") == [csp]

    assert get_resp_header(
             relay([{"Content-Security-Policy", "default-src *"}]),
             "content-security-policy"
           ) == [csp]
  end

  test "origin-acting upstream headers are dropped" do
    conn =
      relay([
        {"Clear-Site-Data", ~s("*")},
        {"Refresh", "0; url=https://evil.example"},
        {"Strict-Transport-Security", "max-age=1"},
        {"Alt-Svc", ~s(h3=":443")}
      ])

    for name <- ~w(clear-site-data refresh strict-transport-security alt-svc) do
      assert get_resp_header(conn, name) == [], name
    end
  end

  test "provider headers and framing rules are unchanged" do
    conn =
      relay([
        {"Content-Type", "text/event-stream"},
        {"x-request-id", "req_1"},
        {"anthropic-ratelimit-requests-remaining", "9"},
        {"retry-after", "3"},
        {"Content-Length", "12"},
        {"Transfer-Encoding", "chunked"},
        {"content-encoding", "identity"}
      ])

    assert get_resp_header(conn, "content-type") == ["text/event-stream"]
    assert get_resp_header(conn, "x-request-id") == ["req_1"]
    assert get_resp_header(conn, "anthropic-ratelimit-requests-remaining") == ["9"]
    assert get_resp_header(conn, "retry-after") == ["3"]
    assert get_resp_header(conn, "content-length") == []
    assert get_resp_header(conn, "transfer-encoding") == []
    assert get_resp_header(conn, "content-encoding") == []
  end
end
