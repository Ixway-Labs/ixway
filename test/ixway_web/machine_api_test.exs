defmodule IxwayWeb.MachineApiTest do
  @moduledoc """
  One spelling of "a machine client sent this", and the format mark that keeps
  the rule "never answer a machine client with HTML" true above the gateway plug.

  The predicates moved here out of `IxwayWeb.Plugs.Gateway` unchanged, and
  `gateway_plug_test.exs` still asserts the claim end to end; what these tests
  add is the half the gateway could never cover — a request that fails *before*
  the gateway runs, which can answer a streaming client with HTML.
  """

  use ExUnit.Case, async: true

  import Plug.Test
  import Plug.Conn

  alias IxwayWeb.MachineApi

  describe "api_surface?/1" do
    @tag :regression
    test "claims every /v1 spelling an SDK or a misconfiguration emits" do
      for path <- [
            "/v1/messages",
            "/v1/chat/completions",
            "/v1/models",
            "/v1",
            # A hand-typed base URL. This used to miss the claim and answer
            # HTML, which a client reports as `Unrecognized token '<'`.
            "/V1/messages",
            # A base_url that already carried /v1, doubled by the SDK.
            "/v1/v1/messages",
            "//v1/messages"
          ] do
        assert MachineApi.api_surface?(path), "expected #{path} to be claimed"
      end
    end

    test "claims the served roots in bare form" do
      for path <- [
            "/messages",
            "/messages/count_tokens",
            "/chat/completions",
            "/embeddings",
            "/models"
          ] do
        assert MachineApi.api_surface?(path), "expected #{path} to be claimed"
      end
    end

    test "leaves the dashboard, the tail and the dev surfaces to the router" do
      for path <- ["/", "/tail", "/dev/dashboard", "/users/log-in", "/tidewave/mcp", "/settings"] do
        refute MachineApi.api_surface?(path), "expected #{path} to fall through"
      end
    end

    test "does not claim the retrieval channel" do
      # The gateway plug is mounted before `IxwayWeb.Plugs.Retrieval`, so a
      # claim here would 404 the channel before it ever ran.
      refute MachineApi.api_surface?("/mcp")
      # Nor the control MCP, which the router serves (ADR-0281).
      refute MachineApi.api_surface?("/api/mcp")
    end
  end

  describe "machine?/1" do
    test "covers the retrieval channel that api_surface?/1 deliberately does not" do
      assert MachineApi.machine?("/mcp")
      assert MachineApi.machine?("/mcp/")
      assert MachineApi.machine?("/v1/messages")
      refute MachineApi.machine?("/tidewave/mcp")
      refute MachineApi.machine?("/dev/dashboard")
    end
  end

  describe "the admin and annotation APIs" do
    test "are machine surfaces, so an exception there never negotiates to HTML" do
      assert MachineApi.machine?("/api/admin/keys")
      assert MachineApi.machine?("/api/telemetry/outcomes")
      assert MachineApi.machine?("/v1/systemone")
      assert MachineApi.machine?("/systemone")
      # A dashboard page that merely starts with the same letters.
      refute MachineApi.machine?("/api-docs")
    end
  end

  describe "dialect?/1 and ixway_surface?/1 (ADR-0136)" do
    test "a model route speaks its provider's dialect" do
      for path <- [
            "/v1/messages",
            "/v1/messages/count_tokens",
            "/v1/chat/completions",
            "/v1/completions",
            "/v1/embeddings",
            "/v1/responses",
            "/v1/models",
            # The gateway's unserved-/v1 catch-all answers in a dialect too.
            "/v1/audio/speech",
            "/V1/ixway/feedback"
          ] do
        assert MachineApi.dialect?(path), "expected #{path} to be a dialect path"
        refute MachineApi.ixway_surface?(path)
      end
    end

    test "ixway's own surfaces are not dialect paths, even under /v1" do
      for path <- [
            "/api/admin/keys",
            "/api/telemetry/feedback",
            "/v1/ixway/quotes",
            "/v1/ixway",
            "/v1/systemone",
            "/v1/traces",
            "/mcp",
            "/api/mcp"
          ] do
        assert MachineApi.ixway_surface?(path), "expected #{path} to be ixway's"
        refute MachineApi.dialect?(path)
      end
    end

    test "a dashboard page is neither" do
      refute MachineApi.dialect?("/settings")
      refute MachineApi.ixway_surface?("/settings")
      refute MachineApi.ixway_surface?("/api-docs")
    end
  end

  describe "error_body/3" do
    test "an ixway surface gets the envelope" do
      assert MachineApi.error_body("/v1/ixway/quotes", 500, "Retry.") ==
               %{"error" => %{"type" => "api_error", "message" => "Retry."}}

      assert %{"error" => %{"type" => "not_found"}} =
               MachineApi.error_body("/api/admin/nope", :not_found, "No.")
    end

    test "an Anthropic path keeps the type wrapper and Anthropic's kinds" do
      assert MachineApi.error_body("/v1/messages", 404, "No.") == %{
               "type" => "error",
               "error" => %{"type" => "not_found_error", "message" => "No."}
             }
    end

    test "an OpenAI-shaped path gets the bare envelope with the vendor's kind" do
      assert MachineApi.error_body("/v1/chat/completions", 401, "Key.") ==
               %{"error" => %{"type" => "authentication_error", "message" => "Key."}}
    end
  end

  describe "normalize_path/1" do
    test "reduces every /v1 spelling to one bare form" do
      assert MachineApi.normalize_path("/v1/messages") == "/messages"
      assert MachineApi.normalize_path("/V1/messages") == "/messages"
      assert MachineApi.normalize_path("/v1/v1/messages") == "/messages"
      assert MachineApi.normalize_path("//v1/messages") == "/messages"
      assert MachineApi.normalize_path("/messages") == "/messages"
    end
  end

  describe "reserved_prefix?/1" do
    test "yields only the canonical spelling Phoenix routes literally" do
      assert MachineApi.reserved_prefix?("/v1/ixway")
      assert MachineApi.reserved_prefix?("/v1/ixway/feedback")
      # A variant Phoenix cannot route stays on the gateway's JSON surface
      # rather than falling through to an HTML 404.
      refute MachineApi.reserved_prefix?("/V1/ixway/feedback")
      refute MachineApi.reserved_prefix?("/v1/v1/ixway")
      refute MachineApi.reserved_prefix?("/v1/ixwayish")
    end
  end

  describe "anthropic?/1" do
    test "separates the envelope with a type wrapper from the bare one" do
      assert MachineApi.anthropic?("/v1/messages")
      assert MachineApi.anthropic?("/messages/count_tokens")
      refute MachineApi.anthropic?("/v1/chat/completions")
      refute MachineApi.anthropic?("/v1/responses")
    end
  end

  describe "the plug" do
    test "marks a machine request json so errors never negotiate to HTML" do
      # `Phoenix.Endpoint.RenderErrors` negotiates a format only when none is
      # set, and falls back to the first configured one — html — for any
      # `Accept` it cannot match. `text/event-stream` is every streaming
      # client we serve, so without this mark the fallback was reachable on
      # the proxy surface in every environment.
      conn =
        conn(:post, "/v1/chat/completions", "")
        |> put_req_header("accept", "text/event-stream")
        |> MachineApi.call([])

      # `RenderErrors` matches on the private key, so that is what is asserted.
      assert conn.private.phoenix_format == "json"
      refute conn.halted
    end

    test "marks the retrieval channel too" do
      conn = conn(:post, "/mcp", "") |> MachineApi.call([])
      assert conn.private.phoenix_format == "json"
    end

    test "leaves a browser request to negotiate for itself" do
      conn =
        conn(:get, "/dev/dashboard")
        |> put_req_header("accept", "text/html")
        |> MachineApi.call([])

      refute Map.has_key?(conn.private, :phoenix_format)
      refute conn.halted
    end

    test "passes every request through untouched otherwise" do
      conn = conn(:post, "/v1/messages", "") |> MachineApi.call([])

      assert conn.state == :unset
      refute conn.halted
    end
  end

  describe "log_level/1" do
    test "drops the proxy surface to :debug and leaves every other request at :info" do
      assert conn(:post, "/v1/messages", "") |> MachineApi.call([]) |> MachineApi.log_level() ==
               :debug

      assert conn(:post, "/v1/traces", "") |> MachineApi.call([]) |> MachineApi.log_level() ==
               :debug

      # ixway's own API outside /v1 is operator traffic, not the request rate.
      assert conn(:get, "/api/keys") |> MachineApi.call([]) |> MachineApi.log_level() == :info
      assert conn(:get, "/sessions") |> MachineApi.call([]) |> MachineApi.log_level() == :info
      # A conn that never passed the plug keeps Phoenix's default.
      assert conn(:post, "/v1/messages", "") |> MachineApi.log_level() == :info
    end

    # `Phoenix.Logger` resolves the level from the `:log` option `Plug.Telemetry`
    # carries in its event metadata, so that option is what is asserted: the
    # suite runs at :warning, and lowering the global level to watch the line
    # disappear would race every async test.
    test "is the level the endpoint's request logger resolves for a proxied request" do
      ref = make_ref()
      handler = "machine-api-log-level-#{inspect(ref)}"

      :telemetry.attach(
        handler,
        [:phoenix, :endpoint, :start],
        &__MODULE__.forward_start/4,
        {self(), ref}
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      IxwayWeb.Endpoint.call(conn(:get, "/v1/models"), [])

      assert_receive {^ref, "/v1/models", {module, function, args}, conn}
      assert apply(module, function, [conn | args]) == :debug
    end
  end

  @doc false
  def forward_start(_event, _measurements, %{conn: conn, options: options}, {pid, ref}) do
    send(pid, {ref, conn.request_path, options[:log], conn})
  end
end
