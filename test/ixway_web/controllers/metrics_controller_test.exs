defmodule IxwayWeb.MetricsControllerTest do
  # Shares the metrics registry and the application env switch.
  use IxwayWeb.ConnCase, async: false

  alias Ixway.Metrics

  setup do
    Metrics.reset()
    on_exit(fn -> Application.delete_env(:ixway, Metrics) end)
    :ok
  end

  defp from(conn, address), do: %{conn | remote_ip: address}

  describe "without a scrape token" do
    test "serves a private peer", %{conn: conn} do
      Metrics.inc("ixway_ledger_rows_total")

      response =
        conn
        |> from({10, 0, 0, 7})
        |> get(~p"/metrics")

      assert response.status == 200
      assert response.resp_body =~ "ixway_ledger_rows_total 1"

      assert Plug.Conn.get_resp_header(response, "content-type") == [
               "text/plain; version=0.0.4; charset=utf-8"
             ]
    end

    test "serves loopback, including an IPv4 peer mapped onto a dual-stack listener", %{
      conn: conn
    } do
      assert get(from(conn, {127, 0, 0, 1}), ~p"/metrics").status == 200
      assert get(from(conn, {0, 0, 0, 0, 0, 0, 0, 1}), ~p"/metrics").status == 200
      assert get(from(conn, {0, 0, 0, 0, 0, 0xFFFF, 0xC0A8, 0x0105}), ~p"/metrics").status == 200
    end

    test "hides itself from a public peer rather than advertising a 401", %{conn: conn} do
      # 404, not 401: an endpoint that is not on offer to this caller should
      # not confirm that it exists.
      assert get(from(conn, {203, 0, 113, 9}), ~p"/metrics").status == 404
      assert get(from(conn, {0x2606, 0x4700, 0, 0, 0, 0, 0, 1}), ~p"/metrics").status == 404
    end
  end

  describe "without a scrape token, behind a reverse proxy" do
    test "a private peer carrying proxy headers is refused", %{conn: conn} do
      for {name, value} <- [
            {"x-forwarded-for", "203.0.113.9"},
            {"x-real-ip", "203.0.113.9"},
            {"forwarded", "for=203.0.113.9"}
          ] do
        response =
          conn
          |> from({172, 18, 0, 2})
          |> put_req_header(name, value)
          |> get(~p"/metrics")

        assert response.status == 404
      end
    end

    test "sidecar proto/host/port headers do not make a direct scrape proxied", %{conn: conn} do
      for {name, value} <- [
            {"x-forwarded-proto", "https"},
            {"x-forwarded-host", "metrics.internal"},
            {"x-forwarded-port", "443"}
          ] do
        response =
          conn
          |> from({172, 18, 0, 2})
          |> put_req_header(name, value)
          |> get(~p"/metrics")

        assert response.status == 200, name
      end
    end

    test "the first proxy-header refusal logs one warning" do
      :persistent_term.erase({Ixway.Metrics.Access, :proxied_refusal_logged})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for _ <- 1..3 do
            build_conn()
            |> from({172, 18, 0, 2})
            |> put_req_header("x-real-ip", "203.0.113.9")
            |> get(~p"/metrics")
          end
        end)

      assert [_] = Regex.scan(~r/refused a private-range peer/, log)
    end

    test "a token still admits a proxied scrape", %{conn: conn} do
      Application.put_env(:ixway, Metrics, scrape_token: "s3cret-scrape")

      response =
        conn
        |> from({172, 18, 0, 2})
        |> put_req_header("x-forwarded-for", "203.0.113.9")
        |> put_req_header("authorization", "Bearer s3cret-scrape")
        |> get(~p"/metrics")

      assert response.status == 200
    end
  end

  describe "public_host?/1" do
    test "separates public hostnames from local ones" do
      assert Ixway.PublicHost.public?("gateway.ixway.ai")
      assert Ixway.PublicHost.public?("203.0.113.9")
      refute Ixway.PublicHost.public?("localhost")
      refute Ixway.PublicHost.public?("example.com")
      refute Ixway.PublicHost.public?("ixway")
      refute Ixway.PublicHost.public?("ixway.home.arpa")
      refute Ixway.PublicHost.public?("10.0.0.5")
      refute Ixway.PublicHost.public?(nil)
    end
  end

  describe "with a scrape token" do
    setup do
      Application.put_env(:ixway, Metrics, scrape_token: "s3cret-scrape")
      :ok
    end

    test "a correct bearer token is served from anywhere", %{conn: conn} do
      response =
        conn
        |> from({203, 0, 113, 9})
        |> put_req_header("authorization", "Bearer s3cret-scrape")
        |> get(~p"/metrics")

      assert response.status == 200
    end

    test "a private peer without the token is refused once a token exists", %{conn: conn} do
      # The private-range default is the *fallback*, not an additional way in:
      # configuring a token must actually close the endpoint.
      assert get(from(conn, {10, 0, 0, 7}), ~p"/metrics").status == 401
    end

    test "a wrong or malformed token is 401, so a misconfigured scrape is diagnosable", %{
      conn: conn
    } do
      for header <- ["Bearer wrong", "s3cret-scrape", "Basic abc"] do
        response =
          conn
          |> from({10, 0, 0, 7})
          |> put_req_header("authorization", header)
          |> get(~p"/metrics")

        assert response.status == 401
      end
    end
  end

  describe "when disabled" do
    test "the endpoint does not exist for anyone", %{conn: conn} do
      Application.put_env(:ixway, Metrics, enabled: false, scrape_token: "s3cret-scrape")

      response =
        conn
        |> from({127, 0, 0, 1})
        |> put_req_header("authorization", "Bearer s3cret-scrape")
        |> get(~p"/metrics")

      assert response.status == 404
    end
  end

  describe "content negotiation" do
    test "answers OpenMetrics when a scraper asks for it", %{conn: conn} do
      response =
        conn
        |> from({127, 0, 0, 1})
        |> put_req_header(
          "accept",
          "application/openmetrics-text;version=1.0.0,text/plain;version=0.0.4;q=0.5,*/*;q=0.1"
        )
        |> get(~p"/metrics")

      assert Plug.Conn.get_resp_header(response, "content-type") == [
               "application/openmetrics-text; version=1.0.0; charset=utf-8"
             ]

      assert String.ends_with?(response.resp_body, "# EOF\n")
    end
  end

  test "the gateway plug does not claim /metrics on its way past", %{conn: conn} do
    # The gateway owns `/v1/**` and its API roots and answers JSON errors for
    # anything under them. `/metrics` must fall through to the router — a
    # regression here reads as "Prometheus gets a 404 JSON envelope".
    response = get(from(conn, {127, 0, 0, 1}), ~p"/metrics")

    assert response.status == 200
    refute response.resp_body =~ "not_found_error"
  end
end
