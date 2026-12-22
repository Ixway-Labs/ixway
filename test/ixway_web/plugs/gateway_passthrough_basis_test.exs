defmodule IxwayWeb.Plugs.GatewayPassthroughBasisTest do
  @moduledoc """
  A client-passthrough request settles as subscription use when the
  credential the client forwarded is a Claude subscription sign-in, and as an
  ordinary catalogue request when it is an API key
  (`Ixway.Gateway.PassthroughBasis`). The credential's value never reaches
  the stored decision.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.Pricing.SubscriptionReference
  alias IxwayWeb.Plugs.Gateway

  @oauth "sk-ant-oat01-fixture-not-a-real-token"
  @api_key "sk-ant-api03-fixture-not-a-real-key"

  setup do
    stub = StubProvider.start(notify: self(), always: "happy-json")
    gateway = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "claude-passthrough",
          provider: :anthropic,
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: :client_passthrough,
          models: ["claude-passthrough-test"],
          priority: 10
        }
      ],
      aliases: [],
      intents: [],
      declared_capabilities: [],
      intent_mappings: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, gateway)
      Registry.reload()
    end)

    {:ok, _key, token} =
      Keys.create_key(%{name: "passthrough-basis-#{System.unique_integer([:positive])}"})

    %{token: token}
  end

  defp relay(token, {header, value}) do
    session = "passthrough-basis-#{System.unique_integer([:positive])}"

    body =
      Jason.encode!(%{
        "model" => "claude-passthrough-test",
        "max_tokens" => 32,
        "stream" => false,
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    conn =
      conn(:post, "/v1/messages", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-ixway-key", token)
      |> put_req_header(header, value)
      |> put_req_header("x-ixway-session-id", session)
      |> Gateway.call([])

    assert conn.status == 200
    assert_receive {:stub_hit, "happy-json", %{headers: forwarded}}
    assert {header, value} in forwarded

    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
  end

  test "a Claude subscription sign-in settles as subscription use", %{token: token} do
    row = relay(token, {"authorization", "Bearer " <> @oauth})

    assert row.cost_basis == "subscription_unallocated"
    assert is_nil(row.cost_usd)
    assert row.routing_decision["feature_values"]["passthrough_plan"] == "claude"
    refute Jason.encode!(row.routing_decision) =~ @oauth

    # The API equivalent prices it from Anthropic's own catalogue.
    assert {:ok, :anthropic, _rates, _source} =
             SubscriptionReference.reference("claude-passthrough", "claude-sonnet-5-5")
  end

  test "an Anthropic API key stays on the catalogue", %{token: token} do
    row = relay(token, {"x-api-key", @api_key})

    refute row.cost_basis == "subscription_unallocated"
    refute Map.has_key?(row.routing_decision["feature_values"], "passthrough_plan")
    refute Jason.encode!(row.routing_decision) =~ @api_key
  end
end
