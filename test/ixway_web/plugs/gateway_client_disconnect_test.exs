defmodule IxwayWeb.Plugs.GatewayClientDisconnectTest do
  @moduledoc """
  What happens when the client hangs up mid-stream.

  This is the money path and it had no test. `Egress.Passthrough` matches
  `{:error, :closed}` from `Plug.Conn.chunk/2` and halts the Finch stream;
  `Egress.ReqLLM` closes its `StreamResponse`; the settled row records
  `client_cancelled`. All three were reachable only through a real socket
  closing, which `Plug.Adapters.Test.Conn` cannot do — so the only assertion
  anywhere near this was `refute result.client_closed` on a request that never
  disconnected.

  The stakes are real: Bandit cannot eagerly kill the handler on disconnect,
  so a relay that does not notice keeps pulling tokens nobody will read, and
  keeps being billed for them.
  """

  use Ixway.DataCase, async: false

  import Plug.Test
  import Plug.Conn

  alias Ixway.Bench.StubProvider
  alias Ixway.ClosingAdapter
  alias Ixway.Gateway.{InFlight, Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  setup do
    on_exit(fn -> Observe.sync() end)

    stub = StubProvider.start()
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "stub",
          base_url: stub,
          dialect: :anthropic,
          engine: :cloud,
          auth: :none,
          models: ["claude-hangup"]
        }
      ],
      aliases: [%{name: "claude-hangup", targets: [%{backend: "stub", model: "claude-hangup"}]}],
      baseline: nil,
      raw_capture: true
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} = Keys.create_key(%{name: "hangup-#{System.unique_integer([:positive])}"})
    Keys.warm_cache()

    %{token: token}
  end

  defp proxy(token, session_id, close_after) do
    body =
      Jason.encode!(%{
        "model" => "claude-hangup",
        "max_tokens" => 64,
        "stream" => true,
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    :post
    |> conn("/v1/messages", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> put_req_header("x-claude-code-session-id", session_id)
    |> ClosingAdapter.wrap(close_after)
    |> Gateway.call(Gateway.init([]))
  end

  defp settled(session_id) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session_id)
  end

  test "a client that hangs up mid-stream settles as cancelled, not as success", %{token: token} do
    session = "hangup-#{System.unique_integer([:positive])}"

    # Succeeds on the first frame, then the socket is gone.
    proxy(token, session, 1)

    row = settled(session)

    assert row.status == "client_cancelled",
           "a disconnect settled as #{row.status} — the waste report reads this column"

    assert row.interrupted == true
  end

  test "the relay stops early rather than draining the whole upstream stream", %{token: token} do
    full = "hangup-full-#{System.unique_integer([:positive])}"
    cut = "hangup-cut-#{System.unique_integer([:positive])}"

    # A generous close_after lets the whole stream through, giving the
    # comparison a real upper bound instead of a guessed one.
    proxy(token, full, 10_000)
    proxy(token, cut, 1)

    complete = settled(full)
    cancelled = settled(cut)

    assert complete.status == "ok"

    capture = fn id ->
      Repo.one!(
        from c in "raw_captures",
          where: c.gateway_request_id == ^Ecto.UUID.dump!(id),
          select: c.response_body
      )
    end

    assert byte_size(capture.(cancelled.id)) < byte_size(capture.(complete.id)),
           "the cancelled request relayed as much as the completed one, so nothing halted"
  end

  test "a non-streaming client that left still has the upstream's usage recorded", %{
    token: token
  } do
    # An edge proxy can give up on a non-streaming request before the
    # upstream answers. The relay used to stop at the first failed write,
    # holding half a JSON document, so the row settled with no usage for a
    # generation the provider had finished and billed.
    # Reading the rest costs nothing more; halting saves nothing.
    session = "hangup-json-#{System.unique_integer([:positive])}"

    body =
      Jason.encode!(%{
        "model" => "claude-hangup",
        "max_tokens" => 64,
        "stream" => false,
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    :post
    |> conn("/v1/messages", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> put_req_header("x-claude-code-session-id", session)
    |> put_req_header("x-stub-scenario", "happy-json-split")
    |> ClosingAdapter.wrap(0)
    |> Gateway.call(Gateway.init([]))

    row = settled(session)
    assert row.status == "client_cancelled"
    assert row.usage["output_tokens"] == 89
    assert row.usage["input_tokens"] == 472
  end

  test "the in-flight lease is released even when the client vanishes", %{token: token} do
    # A leaked lease marks the backend permanently busier than it is, and
    # saturation is what triggers diversion.
    session = "hangup-lease-#{System.unique_integer([:positive])}"

    proxy(token, session, 1)

    assert InFlight.depth("stub") == 0
  end
end
