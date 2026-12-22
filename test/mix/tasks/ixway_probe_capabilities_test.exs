defmodule Mix.Tasks.Ixway.ProbeCapabilitiesTest do
  use Ixway.DataCase, async: false

  import ExUnit.CaptureIO

  alias Ixway.Gateway.{Capability, Registry}
  alias Ixway.Operator.{Operation, Operations}
  alias Mix.Tasks.Ixway.ProbeCapabilities

  @features ~w(tools vision thinking audio completion)

  setup do
    gateway = Application.fetch_env!(:ixway, Ixway.Gateway)
    previous = Capability.all()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, gateway)
      Capability.reset()
      :ets.insert(Capability.Descriptors, previous)
      Registry.reload()
    end)

    Capability.reset()
    configure([])
  end

  test "nothing is queried without a supported engine" do
    assert capture_io(fn -> ProbeCapabilities.run([]) end) =~ "nothing to probe"
  end

  test "the operation distinguishes verified, unknown and unavailable models" do
    local_engines()

    assert {:ok, op} =
             Operations.request("probe_capabilities", %{confirmation: "probe_capabilities"})

    assert :ok = Operations.perform(op.id)
    assert %Operation{status: "succeeded", result: result} = Repo.get!(Operation, op.id)
    by_id = Map.new(result["backends"], &{&1["backend"], &1})
    assert map_size(by_id) == 2
    assert %{"status" => "unreachable", "models" => []} = by_id["down"]

    assert %{
             "status" => "ok",
             "models" => [
               %{"model" => "current", "status" => "verified", "capabilities" => @features},
               %{"model" => "legacy", "status" => "unknown"},
               %{"model" => "missing", "status" => "failed"}
             ]
           } = by_id["local"]

    assert result["descriptors"] == 1
    assert_only_current_verified()
  end

  test "the CLI keeps the declared class and withholds raw upstream failures" do
    local_engines()

    errors =
      capture_io(:stderr, fn ->
        output = capture_io(fn -> ProbeCapabilities.run([]) end)
        assert output =~ "current: tools, vision, thinking, audio, completion"
        assert output =~ "legacy: engine reports none"
        assert output =~ "1 descriptor(s) recorded"
      end)

    assert errors =~ "unreachable"
    assert errors =~ "missing: probe failed"
    refute errors =~ "private-engine-body"
    assert_only_current_verified()
  end

  defp assert_only_current_verified do
    assert %{provenance: :verified, class: :frontier, capabilities: features} =
             Capability.describe("local", "current")

    assert features == MapSet.new([:tools, :vision, :thinking, :audio, :completion])

    for model <- ~w(legacy missing) do
      assert %{provenance: :unknown} = Capability.describe("local", model)
    end
  end

  defp local_engines do
    {:ok, pid} = Bandit.start_link(plug: &serve/2, ip: :loopback, port: 0)
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    backend = %{
      id: "local",
      engine: :ollama,
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:#{port}",
      models: ["current"]
    }

    configure([
      backend,
      %{backend | id: "down", base_url: backend.base_url <> "/down"},
      %{backend | id: "skip", engine: :vllm}
    ])

    Capability.put("local", "current", [:tools], :declared, :frontier)
  end

  defp configure(backends) do
    Application.put_env(:ixway, Ixway.Gateway, backends: backends, aliases: [], baseline: nil)
    :ok = Registry.reload()
  end

  defp serve(%{request_path: "/api/tags"} = conn, _) do
    Req.Test.json(conn, %{
      models: [
        %{name: "current"},
        %{},
        %{name: nil},
        %{name: ""},
        %{name: "legacy"},
        %{name: "missing"}
      ]
    })
  end

  defp serve(%{request_path: "/api/show"} = conn, _) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)

    case Jason.decode!(body) do
      %{"model" => "current"} -> Req.Test.json(conn, %{capabilities: @features ++ ["future"]})
      %{"model" => "legacy"} -> Req.Test.json(conn, %{})
      %{"model" => "missing"} -> Plug.Conn.send_resp(conn, 404, "private-engine-body")
    end
  end

  defp serve(conn, _), do: Plug.Conn.send_resp(conn, 404, "")
end
