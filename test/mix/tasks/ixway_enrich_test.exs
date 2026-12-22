defmodule Mix.Tasks.Ixway.EnrichTest do
  use Ixway.DataCase, async: false

  import ExUnit.CaptureIO

  alias Ixway.Gateway.Registry
  alias Ixway.Observe.Enrich
  alias Ixway.TreeCorpus
  alias Mix.Tasks.Ixway.Enrich, as: EnrichTask

  setup do
    gateway = Application.fetch_env!(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, gateway)
      Registry.reload()
    end)
  end

  test "dry runs spend nothing, one rate limit retries and both success and rejection are memoized" do
    assert capture_io(fn -> EnrichTask.run(["--dry-run"]) end) =~ "Nothing to measure"
    TreeCorpus.seed_and_derive(store_content: true)
    [first, second] = Enrich.candidates(2)
    assert first.model == second.model
    owner = self()
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    server = fn conn, _ ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      %{"model" => model} = data = Jason.decode!(body)
      component? = Map.has_key?(data, "tools") or Map.has_key?(data, "system")
      send(owner, {:count, conn.request_path, model, component?})
      n = Agent.get_and_update(calls, fn n -> {n, n + 1} end)

      case n do
        0 -> Req.Test.json(conn, %{"input_tokens" => 8})
        1 -> conn |> Plug.Conn.put_resp_header("retry-after", "0") |> Plug.Conn.send_resp(429, "")
        2 -> Req.Test.json(conn, %{"input_tokens" => 108})
        _ -> Plug.Conn.send_resp(conn, 400, "")
      end
    end

    pid = start_supervised!({Bandit, plug: server, ip: :loopback, port: 0})
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "count-local",
          dialect: :anthropic,
          engine: :ollama,
          base_url: "http://127.0.0.1:#{port}",
          auth: :none,
          models: [first.model],
          supports_count_tokens: true
        }
      ],
      aliases: [],
      baseline: nil
    )

    Registry.reload()
    args = ~w(--limit 2 --backend count-local --rpm 60000)
    assert capture_io(fn -> EnrichTask.run(["--dry-run" | args]) end) =~ "2 candidate(s)"
    assert_raise Mix.Error, ~r/No usable backend/, fn -> EnrichTask.run(~w(--backend absent)) end
    refute_received {:count, _, _, _}

    output = capture_io(fn -> EnrichTask.run(args) end)
    assert output =~ "rate limited"
    assert output =~ "100 tokens"
    assert output =~ "1 measured, 1 memoized as failed"
    model = first.model

    for component? <- [false, true, true, true] do
      assert_received {:count, "/v1/messages/count_tokens", ^model, ^component?}
    end

    remaining = Enrich.candidates(100)
    refute Enum.any?(remaining, &(&1.hash in [first.hash, second.hash]))
    capture_io(fn -> EnrichTask.run(["--repin"]) end)
    refute_received {:count, _, _, _}
  end
end
