defmodule IxwayWeb.RoutingProfileFixtures do
  @moduledoc "An isolated two-model topology and interactions shared by the list and flow editors."

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest

  alias Ixway.Gateway.Registry
  alias Ixway.Operator.{Connections, GatewayConfig, SettingsCache}
  alias Ixway.Pricing.Table, as: PricingTable
  alias Ixway.Routing.Intelligence.Config, as: JudgeConfig

  @endpoint IxwayWeb.Endpoint

  def local_topology(_context) do
    original = Application.get_env(:ixway, Ixway.Gateway)

    saved =
      for key <- ["gateway.topology", JudgeConfig.setting()],
          do: {key, :ets.lookup(SettingsCache.table(), key)}

    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    :ets.delete(SettingsCache.table(), "gateway.topology")

    # The price snapshot is node-wide ETS: an earlier test's rolled-back rows
    # (a wildcard especially) can outlive its sandbox and price these targets.
    :ok = PricingTable.refresh()
    Registry.reload()

    on_exit(fn ->
      for {key, rows} <- saved do
        :ets.delete(SettingsCache.table(), key)
        Enum.each(rows, &:ets.insert(SettingsCache.table(), &1))
      end

      SettingsCache.delete("routing.stage.confidence_threshold")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "edit-local",
                 "models" => "fast,smart",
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
                 %{"backend" => "edit-local", "model" => "fast", "class" => "standard"},
                 %{"backend" => "edit-local", "model" => "smart", "class" => "frontier"}
               ],
               nil
             )

    :ok
  end

  @fast %{"backend" => "edit-local", "model" => "fast"}
  @smart %{"backend" => "edit-local", "model" => "smart"}

  def save_profile(overrides) do
    profile =
      Map.merge(
        %{
          "name" => "ixway/edit",
          "capability" => "standard",
          "targets" => [@fast, @smart],
          "mode" => "shadow",
          "pin" => true,
          "strategy" => %{"module" => "Ixway.Gateway.Routing.Declared", "opts" => %{}}
        },
        overrides
      )

    assert {:ok, _} = Connections.put_profile(%{"original" => nil, "profile" => profile}, nil)
    profile["name"]
  end

  def stored(name), do: Enum.find(GatewayConfig.editable()["intents"], &(&1["name"] == name))

  def open(conn, name),
    do: live(conn, "/configure/routing?" <> URI.encode_query(profile: name))

  def choose(view, module, opts \\ %{}) do
    html =
      view
      |> form("#routing-profile-form", profile: %{strategy: inspect(module)})
      |> render_change()

    if opts == %{},
      do: html,
      else: view |> form("#routing-profile-form", profile: %{opts: opts}) |> render_change()
  end

  def lane_order(view, index) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#routing-task-lanes-#{index}-models [data-target]")
    |> LazyHTML.attribute("data-target")
    |> Enum.map(&(&1 |> Jason.decode!() |> List.last()))
  end

  # A lane's model picker, as the form posts it.

  def lane_models(view, index, targets) do
    lane = %{"present" => "1", "targets" => Enum.map(targets, &encode/1)}

    view
    |> form("#routing-profile-form", profile: %{tasks: %{to_string(index) => lane}})
    |> render_change()
  end

  def encode(%{"backend" => backend, "model" => model}), do: Jason.encode!([backend, model])

  # Narabe acknowledges a move; consume its reply before another library's
  # test helper awaits the same LiveView's next reply (for example Hakushi).
  def move_models(view, id, models, opts) do
    Narabe.Test.move(view, id, models, opts)
    %{proxy: {ref, _topic, _pid}} = view
    assert_receive {^ref, {:reply, reply}}
    reply
  end
end
