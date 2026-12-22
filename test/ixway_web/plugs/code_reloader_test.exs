defmodule IxwayWeb.Plugs.CodeReloaderTest do
  @moduledoc """
  A failed compile must not answer a machine client with HTML, and must say it
  is worth retrying.

  The failure these assertions guard against: a half-written LiveView can
  make `Phoenix.CodeReloader` answer a streaming client with its HTML
  compile-error page under a 500, for an edit in a file the request never
  touched. The client reads it as a server error and ends a long run.

  The plug is mounted only under `code_reloading?`, so it never runs in this
  environment — but `Phoenix.CodeReloader.init/1` installs the reloader as an
  injectable option, which is what lets the outcome be asserted here without a
  broken tree.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Plug.Test
  import Plug.Conn

  alias IxwayWeb.Plugs.CodeReloader

  # A representative console transcript.
  @output """
  Compiling 1 file (.ex)
  error: undefined function interrupted_hint/1 (expected IxwayWeb.WasteLive to define such a function or for it to be imported, but none are available)
  lib/ixway_web/live/waste_live.ex:259
  ** (CompileError) lib/ixway_web/live/waste_live.ex: cannot compile module IxwayWeb.WasteLive (errors have been logged)
  """

  defp call(method, path, output) do
    opts = CodeReloader.init(reloader: fn _endpoint, _opts -> reload_result(output) end)

    conn =
      conn(method, path, "")
      |> put_private(:phoenix_endpoint, IxwayWeb.Endpoint)

    capture_log(fn -> send(self(), {:conn, CodeReloader.call(conn, opts)}) end)

    receive do
      {:conn, conn} -> conn
    after
      0 -> flunk("the plug returned no conn")
    end
  end

  defp reload_result(:ok), do: :ok
  defp reload_result(output), do: {:error, output}

  defp body(conn), do: Jason.decode!(conn.resp_body)

  describe "a machine client" do
    test "is refused as retryable JSON, never the HTML compile page" do
      conn = call(:post, "/v1/chat/completions", @output)

      assert conn.halted
      assert conn.status >= 500
      assert [content_type] = get_resp_header(conn, "content-type")
      assert content_type =~ "application/json"
      refute conn.resp_body =~ "<!DOCTYPE html>"
      refute conn.resp_body =~ "<html"
    end

    test "is told how long to wait, so a mid-save reload does not end a run" do
      conn = call(:post, "/v1/chat/completions", @output)

      assert [retry_after] = get_resp_header(conn, "retry-after")
      assert {seconds, ""} = Integer.parse(retry_after)
      assert seconds > 0
    end

    test "is handed the compiler's own first lines, not a page to scrape" do
      message = body(call(:post, "/v1/chat/completions", @output))["error"]["message"]

      assert message =~ "undefined function interrupted_hint/1"
      assert message =~ "lib/ixway_web/live/waste_live.ex:259"
      # The banner is noise in a client transcript; the failure is not.
      refute message =~ "Compiling 1 file"
    end

    test "an Anthropic path gets the envelope and the status its SDK retries" do
      conn = call(:post, "/v1/messages", @output)

      assert conn.status == 529
      assert %{"type" => "error", "error" => %{"type" => "overloaded_error"}} = body(conn)
    end

    test "an OpenAI-shaped path gets the bare envelope and a 503" do
      conn = call(:post, "/v1/chat/completions", @output)

      assert conn.status == 503
      assert %{"error" => %{"type" => "overloaded_error"}} = body(conn)
      refute Map.has_key?(body(conn), "type")
    end

    test "the retrieval channel is refused the same way" do
      conn = call(:post, "/mcp", @output)

      assert conn.halted
      assert [content_type] = get_resp_header(conn, "content-type")
      assert content_type =~ "application/json"
    end

    test "an ixway surface gets ixway's envelope, retryable, not a dialect's" do
      for path <- ["/v1/ixway/quotes", "/api/admin/keys", "/mcp"] do
        conn = call(:post, path, @output)

        assert conn.status == 503
        assert get_resp_header(conn, "retry-after") != []

        assert %{"error" => %{"type" => "unavailable", "message" => message}} = body(conn)
        assert Map.keys(body(conn)) == ["error"]
        assert message =~ "undefined function interrupted_hint/1"
      end
    end

    test "passes through untouched when the tree compiles" do
      conn = call(:post, "/v1/messages", :ok)

      refute conn.halted
      assert conn.state == :unset
    end
  end

  describe "a browser" do
    test "still gets Phoenix's HTML page with the whole transcript" do
      conn = call(:get, "/dev/dashboard", @output)

      assert conn.halted
      assert conn.status == 500
      assert [content_type] = get_resp_header(conn, "content-type")
      assert content_type =~ "text/html"
      assert conn.resp_body =~ "interrupted_hint/1"
    end

    test "passes through untouched when the tree compiles" do
      conn = call(:get, "/dev/dashboard", :ok)

      refute conn.halted
      assert conn.state == :unset
    end
  end

  describe "the message" do
    test "drops ANSI colour the compiler wrote for a terminal" do
      message =
        body(call(:post, "/v1/chat/completions", "\e[31merror:\e[0m something broke"))["error"][
          "message"
        ]

      assert message == "error: something broke"
    end

    test "is bounded, so a wall of context cannot become the response" do
      message =
        body(call(:post, "/v1/chat/completions", "error: " <> String.duplicate("x", 5_000)))[
          "error"
        ]["message"]

      assert String.ends_with?(message, "…")
      assert byte_size(message) < 500
    end

    test "still says something useful when the compiler said nothing" do
      message = body(call(:post, "/v1/chat/completions", ""))["error"]["message"]

      assert message =~ "recompiling"
    end
  end
end
