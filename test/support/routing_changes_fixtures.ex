defmodule Ixway.RoutingChangesFixtures do
  @moduledoc """
  A topology for routing-change tests: one local backend serving `fast` and
  `slow` at Standard, and `ixway/w7-base` listing `fast`. Callers restore
  the gateway configuration with `restore_topology/1` on exit.
  """

  import ExUnit.Assertions

  alias Ixway.Gateway.Registry
  alias Ixway.Operator.{Connections, SettingsCache}

  @topology "gateway.topology"

  @doc "Installs the fixture topology and returns what `restore_topology/1` needs."
  def install_topology! do
    original = Application.get_env(:ixway, Ixway.Gateway)
    saved = :ets.lookup(SettingsCache.table(), @topology)

    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    :ets.delete(SettingsCache.table(), @topology)
    Registry.reload()

    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "w7-local",
                 "models" => "fast, slow",
                 "engine" => "local",
                 "dialect" => "openai_chat",
                 "base_url" => "http://localhost:1",
                 "auth" => "none"
               },
               nil
             )

    assert {:ok, _} =
             Connections.save_models(
               [
                 %{"backend" => "w7-local", "model" => "fast", "class" => "standard"},
                 %{"backend" => "w7-local", "model" => "slow", "class" => "standard"}
               ],
               nil
             )

    assert {:ok, _} =
             Connections.put_profile(
               %{"original" => nil, "profile" => profile("ixway/w7-base", ["fast"])},
               nil
             )

    Registry.reload()
    {original, saved}
  end

  @doc "Restores what `install_topology!/0` replaced."
  def restore_topology({original, saved}) do
    :ets.delete(SettingsCache.table(), @topology)
    Enum.each(saved, &:ets.insert(SettingsCache.table(), &1))
    Application.put_env(:ixway, Ixway.Gateway, original)
    Registry.reload()
  end

  @doc "A Declared, Standard profile over `models` on `w7-local`."
  def profile(name, models) do
    %{
      "name" => name,
      "capability" => "standard",
      "targets" => Enum.map(models, &%{"backend" => "w7-local", "model" => &1}),
      "strategy" => %{"module" => "Ixway.Gateway.Routing.Declared", "opts" => %{}},
      "mode" => "shadow",
      "pin" => true
    }
  end
end
