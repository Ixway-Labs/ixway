defmodule Ixway.Bench.RssFixture do
  @moduledoc false

  alias Ixway.Bench.{Regression, StubProvider, Sustained}
  alias Ixway.Bench.RssFixture.LeakyStub

  def isolated_pair, do: isolated(:measure_pair)
  def isolated_clean, do: isolated(:measure_clean)

  defp isolated(measure) do
    {:ok, peer, _node} =
      :peer.start_link(%{
        connection: :standard_io,
        args: [~c"+S", ~c"2:2", ~c"-pa" | :code.get_path()]
      })

    try do
      :peer.call(peer, __MODULE__, measure, [], 30_000)
    after
      :peer.stop(peer)
    end
  end

  # Only the HTTP bench dependencies start here. In particular, this peer
  # never boots the ixway application, database pools, jobs or gateway.
  defp start_client do
    {:ok, _apps} = Application.ensure_all_started(:bandit)
    {:ok, _apps} = Application.ensure_all_started(:finch)
    Logger.configure(level: :warning)
    {:ok, _finch} = Finch.start_link(name: Ixway.Finch)
  end

  def measure_clean do
    start_client()
    url = start_stub(StubProvider)
    %{"succeeded" => 1} = lane(url, 5, 200)
    lane(url, 50, 1_000)
  end

  def measure_pair do
    start_client()
    clean_url = start_stub(StubProvider)
    leaky_url = start_stub(LeakyStub)

    # Load and exercise the same client/stream/measurement path before its
    # baseline is sampled; none of this warmup allocates a retained seed.
    _warmup = lane(clean_url, 10, 200)
    Regression.arm(:leak)

    try do
      clean = lane(clean_url, 80, 1_000)
      leaky = lane(leaky_url, 80, 1_000)

      {retained_entries, retained_bytes} =
        :ets.foldl(
          fn {_id, binary}, {entries, bytes} -> {entries + 1, bytes + byte_size(binary)} end,
          {0, 0},
          :ixway_bench_leak
        )

      %{
        clean: clean,
        leaky: leaky,
        retained_entries: retained_entries,
        retained_bytes: retained_bytes,
        os_pid: System.pid()
      }
    after
      Regression.disarm(:leak)
    end
  end

  defp start_stub(plug) do
    {:ok, pid} =
      Bandit.start_link(
        plug: {plug, always: "bench-stream"},
        scheme: :http,
        ip: :loopback,
        port: 0
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}/v1/messages"
  end

  defp lane(url, rps, duration_ms) do
    Sustained.run(
      url: url,
      headers: [{"content-type", "application/json"}],
      body:
        Jason.encode!(%{
          "model" => "claude-bench",
          "stream" => true,
          "messages" => [%{"role" => "user", "content" => "bench"}]
        }),
      rps: rps,
      duration_ms: duration_ms
    )
  end

  defmodule LeakyStub do
    @moduledoc false
    @behaviour Plug

    @impl true
    def init(opts), do: StubProvider.init(opts)

    @impl true
    def call(conn, config) do
      Regression.apply_to_request(:leak, conn)
      StubProvider.call(conn, config)
    end
  end
end
