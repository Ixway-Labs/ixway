defmodule IxwayWeb.Plugs.GatewayModelFailoverTest do
  @moduledoc """
  A 404 from a backend the router picked means the routing table was wrong
  about what that backend serves — not that the backend is unhealthy, and not
  that the model exists nowhere.

  Found live: a local-first alias named an Ollama model that was
  not pulled, and the request returned Ollama's 404 byte-exact while a
  perfectly good cloud target sat declared behind it. That makes a local-first
  alias fail closed the moment its local model is absent, which is the whole
  situation the alias exists to survive.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  setup do
    on_exit(fn -> Observe.sync() end)

    absent = StubProvider.start(always: "error-404")
    healthy = StubProvider.start(always: "happy-json")
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "local",
          dialect: :anthropic,
          engine: :ollama,
          base_url: absent,
          auth: :none,
          models: ["claude-failover-test", "claude-local-only"],
          priority: 10
        },
        %{
          id: "cloud",
          dialect: :anthropic,
          engine: :cloud,
          base_url: healthy,
          auth: :none,
          models: ["claude-failover-test"],
          priority: 20
        }
      ],
      aliases: [
        %{
          name: "claude-local-first",
          targets: [
            %{backend: "local", model: "claude-failover-test"},
            %{backend: "cloud", model: "claude-failover-test"}
          ]
        }
      ],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} =
      Keys.create_key(%{name: "failover-#{System.unique_integer([:positive])}"})

    %{token: token}
  end

  defp proxy(token, model, session_id) do
    body =
      Jason.encode!(%{
        "model" => model,
        "max_tokens" => 16,
        "stream" => false,
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    conn(:post, "/v1/messages", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> put_req_header("x-claude-code-session-id", session_id)
    |> Gateway.call([])
  end

  defp settled(session_id) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session_id)
  end

  test "a model-not-found 404 diverts to the next declared candidate", %{token: token} do
    session = "failover-404-#{System.unique_integer([:positive])}"

    conn = proxy(token, "claude-local-first", session)

    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["type"] == "message"

    row = settled(session)
    assert row.backend_id == "cloud"
    assert row.status == "ok"

    # The 404 must still be visible in the trace, or a permanently broken
    # local target hides behind a working fallback forever.
    outcomes = Enum.map(row.routing_decision["attempts"], & &1["outcome"])
    assert Enum.any?(outcomes, &(&1["http_status"] == 404))
  end

  test "a 404 does not cool the backend down", %{token: token} do
    # Cooling down on a missing model would pull the backend out of rotation
    # for every *other* model it serves perfectly well.
    assert proxy(token, "claude-local-first", "failover-cd-#{System.unique_integer([:positive])}").status ==
             200

    # Vacuous without the assertion above: a registry that never saw a request
    # reports no cooldown either.
    refute Registry.cooled_down?("local")
  end

  test "with no candidate left, the 404 relays byte-exact", %{token: token} do
    # Divert-on-404 must not become swallow-on-404: a model that exists nowhere
    # still has to surface as the upstream reported it.
    session = "failover-last-#{System.unique_integer([:positive])}"

    # claude-local-only is served by the 404ing backend alone, so there is no
    # second candidate to divert to.
    conn = proxy(token, "claude-local-only", session)

    assert conn.status == 404
    assert conn.resp_body == StubProvider.error_404()
    assert settled(session).status == "upstream_error"
  end
end
