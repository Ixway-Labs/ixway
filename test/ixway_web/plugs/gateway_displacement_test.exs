defmodule IxwayWeb.Plugs.GatewayDisplacementTest do
  @moduledoc """
  Every settled row records the backend's in-flight depth at dispatch, paired
  with the TTFT already on the same row.

  This is the one ingredient with a deadline. Nothing else in the ledger
  records the depth a request faced on arrival, so it cannot be reconstructed
  later — every request served without it is a permanent hole in the data a
  predictor is supposed to learn from.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{InFlight, Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  @model "claude-displacement-test"

  setup do
    on_exit(fn -> Observe.sync() end)
    Ixway.GlobalState.isolate()

    stub = StubProvider.start(always: "happy-json")
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "measured",
          dialect: :anthropic,
          engine: :ollama,
          base_url: stub,
          auth: :none,
          models: [@model],
          priority: 10
        },
        %{
          id: "unusable",
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: {:api_key, {:env, "IXWAY_ABSENT_DISPLACEMENT_TEST"}},
          models: ["claude-never-dispatched"],
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} = Keys.create_key(%{name: "disp-#{System.unique_integer([:positive])}"})
    %{token: token}
  end

  defp proxy(token, session_id, model \\ @model) do
    body =
      Jason.encode!(%{
        "model" => model,
        "max_tokens" => 8,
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

  test "an idle backend records depth 0, paired with a TTFT", %{token: token} do
    session = "disp-idle-#{System.unique_integer([:positive])}"
    assert proxy(token, session).status == 200

    row = settled(session)

    # Zero, not nil: the backend really was idle, and that is a measurement.
    assert row.inflight_at_dispatch == 0
    # The pairing is only useful if both halves are present on the same row.
    assert row.first_byte_at
    assert row.requested_at
  end

  test "the lease is released once the request completes", %{token: token} do
    # Asserting the result: `depth/1` returns 0 for a backend that was never
    # dispatched to at all, so discarding this made the assertion below pass
    # for a 401 or an unrouted model just as readily as for a released lease.
    assert proxy(token, "disp-release-#{System.unique_integer([:positive])}").status == 200

    # A depth that never returns to zero would mark this backend permanently
    # saturated, and saturation is what triggers diversion.
    assert InFlight.depth("measured") == 0
  end

  test "a request dispatched behind others records a non-zero depth", %{token: token} do
    # Hold leases as if two requests were already in flight against this
    # backend, then dispatch a third and check it saw them.
    held = for _ <- 1..2, do: InFlight.checkout("measured")

    session = "disp-busy-#{System.unique_integer([:positive])}"
    assert proxy(token, session).status == 200

    assert settled(session).inflight_at_dispatch == 2

    Enum.each(held, &InFlight.checkin/1)
    assert InFlight.depth("measured") == 0
  end

  test "a request that never reaches a backend records nil, not zero", %{token: token} do
    # nil means "no backend was dispatched to"; zero would claim we observed an
    # idle backend, which is a different and false statement.
    # This model routes to a backend whose credential is unconfigured, so the
    # candidate is skipped before any upstream call. The row still settles.
    session = "disp-nodispatch-#{System.unique_integer([:positive])}"

    assert proxy(token, session, "claude-never-dispatched").status == 500

    row = settled(session)
    assert row.backend_id == nil
    assert row.inflight_at_dispatch == nil
  end
end
