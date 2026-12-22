defmodule IxwayWeb.Plugs.GatewayCopyCapTest do
  @moduledoc """
  The observation copy is capped; the relay is not. A response
  larger than `max_settlement_copy_bytes` must still reach the client
  byte-exact, still settle a ledger row, and must not be mispriced as an
  interrupted stream just because its terminator lies beyond the cap.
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

    stub = StubProvider.start([])
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      backends: [
        %{
          id: "capped",
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: :none,
          models: ["claude-copy-cap-test"],
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false,
      # Far below the happy-stream SSE size, so truncation triggers on a
      # normal fixture stream.
      max_settlement_copy_bytes: 64
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} =
      Keys.create_key(%{name: "copy-cap-#{System.unique_integer([:positive])}"})

    %{token: token}
  end

  test "a copy-capped stream still relays byte-exact and settles uninterrupted", %{token: token} do
    handler_id = "copy-cap-test-#{System.unique_integer([:positive])}"
    parent = self()

    :telemetry.attach(
      handler_id,
      [:ixway, :egress, :copy_truncated],
      fn _event, measurements, _meta, _config ->
        send(parent, {:copy_truncated, measurements})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    session = "copy-cap-#{System.unique_integer([:positive])}"

    body =
      Jason.encode!(%{
        "model" => "claude-copy-cap-test",
        "max_tokens" => 16,
        "stream" => true,
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    conn =
      conn(:post, "/v1/messages", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)
      |> put_req_header("x-claude-code-session-id", session)
      |> Gateway.call([])

    # The relay is untouched by the cap: the client got every byte.
    assert conn.status == 200
    assert conn.resp_body == StubProvider.happy_sse()

    # The cap actually fired (otherwise this test asserts nothing).
    assert_received {:copy_truncated, %{bytes: bytes}} when is_integer(bytes)

    Observe.sync()
    row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)

    # Settled, and not mispriced as an interrupted stream just because the
    # message_stop terminator lies beyond the cap.
    assert row.status == "ok"
    refute row.interrupted
  end
end
