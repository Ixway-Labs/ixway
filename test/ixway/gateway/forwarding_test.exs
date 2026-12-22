defmodule Ixway.Gateway.ForwardingTest do
  @moduledoc """
  Per-backend forwarding controls: validated when the backend is
  built, applied to the relayed headers and query, and today's behaviour
  wherever nothing is declared.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.{Backend, Forwarding}
  alias Ixway.Operator.GatewayConfig

  @backend %{id: "b", auth: {:api_key, {:env, "B_KEY"}}}

  defp build(forwarding, extra \\ %{}) do
    Backend.from_config!(
      Map.merge(
        %{
          id: "b",
          dialect: :anthropic,
          base_url: "https://api.example.test",
          auth: :none,
          models: ["m"],
          forwarding: forwarding
        },
        extra
      )
    )
  end

  describe "normalize!/3" do
    test "nothing declared keeps today's forwarding on a self-hosted install" do
      assert Forwarding.normalize!(nil, nil, @backend, false) == Forwarding.default()
      assert build(nil).forwarding == Forwarding.default()
    end

    test "a managed install denies the tenant-steering headers and the query by default" do
      assert Forwarding.normalize!(nil, nil, @backend, true) == Forwarding.hosted_defaults()

      assert %{
               deny_headers: ["openai-organization", "openai-project", "cf-aig-*"],
               deny_query: :all
             } =
               Forwarding.hosted_defaults()

      # The client's own credential: its organization headers stay its own.
      assert Forwarding.normalize!(nil, nil, %{@backend | auth: :client_passthrough}, true) ==
               Forwarding.default()
    end

    test "normalizes names, sorts pins, and is idempotent" do
      normalized =
        Forwarding.normalize!(
          %{
            "pin_headers" => %{"OpenAI-Organization" => "org-1", "x-tenant" => "t"},
            "deny_headers" => ["CF-AIG-*"],
            "deny_query" => ["api-version"]
          },
          :preserve,
          @backend,
          false
        )

      assert normalized == %{
               trace_context: :preserve,
               pin_headers: [{"openai-organization", "org-1"}, {"x-tenant", "t"}],
               deny_headers: ["cf-aig-*"],
               deny_query: ["api-version"]
             }

      assert Forwarding.normalize!(normalized, nil, @backend, false) == normalized
      assert Forwarding.normalize!(%{deny_query: "*"}, nil, @backend, false).deny_query == :all
    end

    test "refuses what it cannot honour, naming the backend" do
      for {bad, message} <- [
            {%{allow: []}, "unknown field"},
            {%{pin_headers: %{"authorization" => "Bearer x"}}, "cannot be pinned"},
            {%{pin_headers: %{"x-ixway-key" => "k"}}, "cannot be pinned"},
            {%{pin_headers: %{"x-a" => "one\r\ntwo"}}, "one line"},
            {%{pin_headers: %{"x-a" => 1}}, "must be a string"},
            {%{pin_headers: %{"X-A" => "1", "x-a" => "2"}}, "pinned twice"},
            {%{deny_headers: ["bad header"]}, "not a header name"},
            {%{deny_headers: ["*"]}, "not a header name"},
            {%{deny_headers: "openai-project"}, "must be a list"},
            {%{pin_headers: %{"x-a" => "1"}, deny_headers: ["x-*"]}, "both pinned and denied"},
            {%{deny_query: ["*", "a"]}, ~s("*" alone)},
            {"strip", "must be an object"}
          ] do
        error =
          assert_raise ArgumentError, fn -> Forwarding.normalize!(bad, nil, @backend, false) end

        assert error.message =~ "backend b: forwarding:"
        assert error.message =~ message
      end
    end

    test "a topology document's forwarding object reaches the backend, and is checked" do
      decoded =
        GatewayConfig.runtime_backend!(%{
          "id" => "doc",
          "dialect" => "anthropic",
          "base_url" => "https://api.example.test",
          "models" => ["m"],
          "forwarding" => %{"deny_query" => "*"}
        })

      assert Backend.from_config!(decoded).forwarding.deny_query == :all

      assert_raise ArgumentError, ~r/backend doc: forwarding/, fn ->
        decoded |> Map.put(:forwarding, %{"deny_headers" => 7}) |> Backend.from_config!()
      end
    end
  end

  describe "on a managed installation" do
    setup do
      previous = Application.get_env(:ixway, Ixway.Installation)
      Application.put_env(:ixway, Ixway.Installation, mode: :managed)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:ixway, Ixway.Installation, previous),
          else: Application.delete_env(:ixway, Ixway.Installation)
      end)
    end

    test "an operator-credential backend gets the hosted denials; passthrough keeps the client's" do
      stored = build(nil, %{auth: {:api_key, {:secret, "customer-key"}}})
      assert stored.forwarding == Forwarding.hosted_defaults()
      assert build(nil, %{auth: :client_passthrough}).forwarding == Forwarding.default()
    end
  end

  describe "headers/2 and query/2" do
    @client [{"openai-organization", "org-c"}, {"cf-aig-skip-cache", "1"}, {"x-keep", "k"}]

    test "the default changes nothing" do
      assert Forwarding.headers(@client, Forwarding.default()) == @client
      assert Forwarding.query("a=1&b=2", Forwarding.default()) == "a=1&b=2"
    end

    test "trace context is declared beside forwarding and checked with it" do
      assert build(nil, %{trace_context: :preserve}).forwarding.trace_context == :preserve
      assert Backend.trace_context(build(nil)) == :strip

      assert_raise ArgumentError, ~r/trace_context must be :strip or :preserve/, fn ->
        build(nil, %{trace_context: :sometimes})
      end
    end

    test "pins replace the client's value and denials drop by name or prefix" do
      forwarding =
        Forwarding.normalize!(
          %{pin_headers: %{"openai-organization" => "org-op"}, deny_headers: ["cf-aig-*"]},
          nil,
          @backend,
          false
        )

      assert Forwarding.headers(@client, forwarding) ==
               [{"x-keep", "k"}, {"openai-organization", "org-op"}]
    end

    test "query parameters drop whole, keeping the rest byte for byte" do
      named = Forwarding.normalize!(%{deny_query: ["beta", "api version"]}, nil, @backend, false)
      assert Forwarding.query("beta=true&x=%2Fy&api+version=1&z", named) == "x=%2Fy&z"
      assert Forwarding.query("", named) == ""
      assert Forwarding.query("be%74a=1&x=2", named) == "x=2"

      all = Forwarding.normalize!(%{deny_query: ["*"]}, nil, @backend, false)
      assert Forwarding.query("beta=true", all) == ""
    end
  end
end
