defmodule IxwayWeb.Plugs.GatewayRelayMemoryTest do
  @moduledoc """
  A relaying request process holds about one copy of its request body.

  A stream's request process lives for the stream — minutes — and keeps
  whatever it references. It used to keep the parsed body (larger than the
  raw one, because Jason copies every string with an escape out of it) and
  the garbage planning left behind, which a quiet relay may never collect: 3.5–4.8 MB
  resident for a 1.25 MB body, so thousands of streams meant tens of
  gigabytes.

  The upstream below measures the gateway's request process — this test
  process, since `Plug.Test` runs the plug in the caller — at the moment the
  upstream call is open, which is where a stream spends its life. It collects
  that process first, so it asserts what the relay references. Whether the
  gateway's own collection ran shows only in allocated heap, which depends
  on collection timing, so this test does not assert it.
  """

  use Ixway.DataCase, async: false

  @moduletag :regression

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias IxwayWeb.Plugs.Gateway

  defmodule Upstream do
    @moduledoc false
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: Map.new(opts)

    @impl true
    def call(conn, %{relaying: pid}) do
      {:ok, _body, conn} = read_body(conn, length: 50_000_000)

      # Measure what the process references, not the heap it has allocated.
      # Allocation after the gateway's own collection can trigger a minor
      # collection that leaves an old heap behind: after an earlier request in
      # the same VM, the relay held ~33 KB live in an ~88 KB heap.
      true = :erlang.garbage_collect(pid)

      [total_heap_size: words, binary: binaries] =
        Process.info(pid, [:total_heap_size, :binary])

      send(
        pid,
        {:relaying,
         %{
           heap_bytes: words * :erlang.system_info(:wordsize),
           binary_bytes:
             binaries |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
         }}
      )

      conn
      |> put_resp_content_type("text/event-stream")
      |> send_resp(200, StubProvider.happy_sse())
    end
  end

  setup do
    on_exit(fn -> Observe.sync() end)

    pid =
      start_supervised!(
        {Bandit,
         plug: {Upstream, relaying: self()},
         scheme: :http,
         ip: :loopback,
         port: 0,
         startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "relay-memory",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "http://127.0.0.1:#{port}",
          auth: :none,
          models: ["claude-relay-memory-test"],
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

    {:ok, _key, token} =
      Keys.create_key(%{name: "relay-memory-#{System.unique_integer([:positive])}"})

    %{token: token}
  end

  test "a passthrough stream relays holding one copy of the body, not the parsed map", %{
    token: token
  } do
    body = heavy_body()

    conn =
      conn(:post, "/v1/messages", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)
      |> Gateway.call([])

    assert conn.status == 200
    assert_received {:relaying, relaying}

    # This test's own copy of the body is in the count too; the rest is what
    # the gateway kept. That should be its one raw body — before the parsed
    # map was released, every escaped string in it was a second copy.
    held = relaying.binary_bytes - byte_size(body)

    assert held < byte_size(body) * 1.2,
           "relay held #{held} bytes of binaries for a #{byte_size(body)}-byte body " <>
             "(heap #{relaying.heap_bytes})"

    # Measured at ~20-33 KB live once the parsed map is released, against
    # ~140 KB while it was still referenced.
    assert relaying.heap_bytes < 80_000,
           "relay held a #{relaying.heap_bytes}-byte heap"
  end

  # ~2 MB, in the shape a long Claude Code turn has: many messages whose
  # text carries newlines, which is what makes Jason copy a string rather
  # than reference the body.
  defp heavy_body do
    line = String.duplicate("a line of tool output that wraps, ", 4) <> "\n"
    text = String.duplicate(line, 40)

    messages =
      for turn <- 1..400 do
        %{"role" => if(rem(turn, 2) == 1, do: "user", else: "assistant"), "content" => text}
      end

    Jason.encode!(%{
      "model" => "claude-relay-memory-test",
      "max_tokens" => 16,
      "stream" => true,
      "messages" => messages
    })
  end
end
