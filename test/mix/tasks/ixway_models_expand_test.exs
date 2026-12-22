defmodule Mix.Tasks.Ixway.Models.ExpandTest do
  use Ixway.DataCase, async: false

  import ExUnit.CaptureIO

  alias Ixway.Gateway.Registry
  alias Ixway.Operator.{Setting, SettingsCache}
  alias Mix.Tasks.Ixway.Models.Expand

  @topology "gateway.topology"
  @cloud %{"id" => "cloud", "provider" => "anthropic", "auth" => "client_passthrough"}

  setup do
    gateway = Application.fetch_env!(:ixway, Ixway.Gateway)
    previous = :ets.lookup(SettingsCache.table(), @topology)
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    SettingsCache.delete(@topology)
    Registry.reload()

    on_exit(fn ->
      SettingsCache.delete(@topology)
      :ets.insert(SettingsCache.table(), previous)
      Application.put_env(:ixway, Ixway.Gateway, gateway)
      Registry.reload()
    end)
  end

  test "an empty topology or a literal allowlist needs no change" do
    assert capture_io(fn -> Expand.run([]) end) =~ "No backends"
    document = store([Map.put(@cloud, "models", ["custom-snapshot"])])
    assert capture_io(fn -> Expand.run(["--write"]) end) =~ "No model patterns"
    assert stored() == document
  end

  test "a complete catalogue stays dynamic and explicitly routed snapshots are preserved" do
    backend = @cloud |> Map.put("id", "pinned") |> Map.put("models", ["pinned-*", "stable"])
    target = %{"backend" => "pinned", "model" => "pinned-private-snapshot"}

    document =
      store([Map.put(@cloud, "models", ["*"]), backend], [
        %{"name" => "private-alias", "targets" => [target]}
      ])

    warning =
      capture_io(:stderr, fn ->
        preview = capture_io(fn -> Expand.run([]) end)
        assert preview =~ "follows its provider catalogue"
        assert preview =~ "pinned-private-snapshot is in no catalogue"
        assert preview =~ "Nothing written"
      end)

    assert warning =~ "matched nothing: pinned-*"
    assert stored() == document

    capture_io(:stderr, fn ->
      assert capture_io(fn -> Expand.run(["--write"]) end) =~ "Written."
    end)

    [cloud, pinned] = stored()["backends"]
    assert cloud["models"] in [nil, []]
    assert pinned["models"] == ["pinned-private-snapshot", "stable"]
    assert {:ok, active} = Registry.backend("pinned")
    assert active.models == pinned["models"]
  end

  test "a partial pattern uses the provider's model list and excludes unrelated names" do
    plug = fn conn, _ ->
      result =
        case conn.request_path do
          "/api/tags" ->
            %{
              models: [
                %{name: "small-v1:local"},
                %{name: "small-v2:cloud"},
                %{name: "other:local"}
              ]
            }

          "/api/show" ->
            %{capabilities: ["completion"]}
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(result))
    end

    {:ok, pid} = Bandit.start_link(plug: plug, ip: :loopback, port: 0)
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    store([
      %{
        "id" => "local",
        "engine" => "ollama",
        "dialect" => "openai_chat",
        "base_url" => "http://127.0.0.1:#{port}",
        "auth" => "none",
        "models" => ["small-*:local"]
      }
    ])

    assert capture_io(fn -> Expand.run(["--write"]) end) =~ "Written."
    assert [%{"models" => ["small-v1:local"]}] = stored()["backends"]
  end

  test "an unmatched pattern with a dangling target is reported without persisting the proposal" do
    target = %{"backend" => "cloud", "model" => "other-model"}

    document =
      store([Map.put(@cloud, "models", ["missing-*"])], [
        %{"name" => "broken", "targets" => [target]}
      ])

    warning =
      capture_io(:stderr, fn ->
        capture_io(fn ->
          assert_raise Mix.Error, ~r/no model IDs/, fn -> Expand.run(["--write"]) end
        end)
      end)

    assert warning =~ "broken → cloud/other-model"
    assert stored() == document
  end

  # This task repairs legacy documents rejected by the current settings writer.
  defp store(backends, aliases \\ []) do
    document = %{"backends" => backends, "aliases" => aliases}
    Repo.insert!(%Setting{key: @topology, value: %{"value" => document}})
    document
  end

  defp stored, do: Repo.get!(Setting, @topology).value["value"]
end
