defmodule IxwayWeb.LocalFirstProfileControlsTest do
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import IxwayWeb.ConfigureReview

  alias Ixway.Gateway.Registry
  alias Ixway.Operator.{Connections, SettingsCache}

  setup :register_and_log_in_user

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [],
      aliases: [],
      intents: [],
      baseline: nil
    )

    :ets.delete(SettingsCache.table(), "gateway.topology")
    Registry.reload()

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    for {id, location} <- [{"a-cloud", "cloud"}, {"z-local", "local"}] do
      assert {:ok, _} =
               Connections.add_provider(
                 %{
                   "id" => id,
                   "engine" => "vllm",
                   "location" => location,
                   "dialect" => "openai_chat",
                   "base_url" => "http://127.0.0.1:65534",
                   "auth" => "none",
                   "models" => "m",
                   "class" => "standard"
                 },
                 nil
               )
    end

    %{local: target("z-local"), cloud: target("a-cloud")}
  end

  # The profile editor stages every change; the review bar saves it.
  test "reviewed target order and unsaved serving policy survive background refresh", %{
    conn: conn,
    local: local,
    cloud: cloud
  } do
    {:ok, view, _} = live(conn, ~p"/configure/routing?profile=new")

    view
    |> form("#routing-profile-form",
      profile: %{
        name_suffix: "reviewed-order",
        display_name: "Mixed GPU draft",
        targets_present: "1",
        targets: [cloud, local],
        mode: "shadow",
        location: "prefer_local",
        placement: "enforce",
        pin: "false",
        latency_kind: "ms"
      }
    )
    |> render_change()

    view |> form("#routing-profile-form", profile: %{latency_ms: "750"}) |> render_change()

    assert Registry.intent("ixway/reviewed-order") == :error
    assert has_element?(view, "#routing-target-a-cloud-m .ix-rank[data-rank='1']")

    view
    |> element("#routing-target-a-cloud-m button[phx-value-direction=down]")
    |> render_click(%{"value" => ""})

    assert has_element?(view, "#routing-target-z-local-m .ix-rank[data-rank='1']")

    # Browser clicks include the button's native (empty) value; it must not
    # replace the target identifier carried by phx-value-target.
    view
    |> element("#routing-target-a-cloud-m button[phx-value-direction=up]")
    |> render_click(%{"value" => ""})

    assert has_element?(view, "#routing-target-a-cloud-m .ix-rank[data-rank='1']")

    view
    |> element("#routing-target-a-cloud-m button[phx-value-direction=down]")
    |> render_click(%{"value" => ""})

    # A full form change posts the picker's order again. It must keep the
    # reviewed order and the whole draft.
    view
    |> form("#routing-profile-form",
      profile: %{targets_present: "1", targets: [cloud, local], display_name: "Still draft"}
    )
    |> render_change()

    send(view.pid, :refresh)
    render(view)
    assert has_element?(view, "#profile_display_name[value='Still draft']")
    assert has_element?(view, "#profile_latency_ms[value='750']")
    assert has_element?(view, "#routing-target-z-local-m .ix-rank[data-rank='1']")
    assert has_element?(view, "#profile_placement input[value=enforce][checked]")
    assert Registry.intent("ixway/reviewed-order") == :error

    save_review(view)
    assert {:ok, profile} = Registry.intent("ixway/reviewed-order")
    assert Enum.map(profile.targets, & &1.backend) == ["z-local", "a-cloud"]
    assert profile.latency == 750
    assert profile.local_first
    assert profile.placement == :enforce
    assert profile.mode == :shadow
    refute profile.pin
  end

  test "editing preserves approved order and latency presets; deselected targets disappear", %{
    conn: conn,
    local: local,
    cloud: cloud
  } do
    assert {:ok, _} =
             Connections.put_profile(
               %{"profile" => profile("ixway/existing", [local, cloud], "interactive")},
               nil
             )

    {:ok, view, _} = live(conn, ~p"/configure/routing?profile=ixway%2Fexisting")

    assert has_element?(view, "#routing-target-z-local-m .ix-rank[data-rank='1']")
    assert has_element?(view, "#profile_latency_kind input[value=interactive][checked]")

    view
    |> form("#routing-profile-form",
      profile: %{display_name: "Preserved", targets_present: "1", targets: [cloud, local]}
    )
    |> render_change()

    save_review(view)
    assert {:ok, current} = Registry.intent("ixway/existing")
    assert current.latency == :interactive
    assert Enum.map(current.targets, & &1.backend) == ["z-local", "a-cloud"]

    view
    |> form("#routing-profile-form", profile: %{targets_present: "1", targets: [cloud]})
    |> render_change()

    refute has_element?(view, "#routing-target-z-local-m")

    view
    |> form("#routing-profile-form",
      profile: %{targets_present: "1", targets: [cloud, local], latency_kind: "batch"}
    )
    |> render_change()

    assert has_element?(view, "#routing-target-a-cloud-m .ix-rank[data-rank='1']")
    save_review(view)
    assert {:ok, updated} = Registry.intent("ixway/existing")
    assert updated.latency == :batch
    assert Enum.map(updated.targets, & &1.backend) == ["a-cloud", "z-local"]
  end

  test "local-only names the cloud model it cannot approve before saving", %{
    conn: conn,
    local: local,
    cloud: cloud
  } do
    {:ok, view, _} = live(conn, ~p"/configure/routing?profile=new")

    view
    |> form("#routing-profile-form",
      profile: %{
        name_suffix: "local-only",
        targets_present: "1",
        targets: [local, cloud],
        location: "local_only"
      }
    )
    |> render_change()

    assert has_element?(view, "#review-bar-problem", "a-cloud / m")
    save_review(view)
    assert has_element?(view, "#review-dialog", "Not saved")
    assert Registry.intent("ixway/local-only") == :error

    view |> element("#review-dialog-cancel") |> render_click()
    assert has_element?(view, "#routing-profile-create #routing-target-a-cloud-m")

    view
    |> form("#routing-profile-form", profile: %{targets_present: "1", targets: [local]})
    |> render_change()

    refute has_element?(view, "#review-bar-problem")
    save_review(view)
    assert {:ok, saved} = Registry.intent("ixway/local-only")
    assert saved.residency == :local_only
    assert Enum.map(saved.targets, & &1.backend) == ["z-local"]
  end

  test "prefer local needs a placement mode, and a token ceiling discloses unpriced exclusions",
       %{conn: conn, local: local} do
    {:ok, view, _} = live(conn, ~p"/configure/routing?profile=new")

    view
    |> form("#routing-profile-form",
      profile: %{
        name_suffix: "guided",
        targets_present: "1",
        targets: [local],
        location: "prefer_local",
        placement: "off",
        max_cost_per_mtok: "2"
      }
    )
    |> render_change()

    assert has_element?(view, "#routing-profile-limits", "needs placement in Shadow or Enforced")
    assert has_element?(view, "#routing-profile-limits", "Excludes unpriced and subscription")
    assert has_element?(view, "#review-bar-problem", "local_first requires placement")
    save_review(view)
    assert Registry.intent("ixway/guided") == :error
  end

  defp target(backend), do: Jason.encode!([backend, "m"])

  # A whole profile as the topology spells it; `targets` are the form's
  # JSON-encoded pairs.
  defp profile(name, targets, latency),
    do: %{
      "name" => name,
      "targets" =>
        Enum.map(targets, fn target ->
          [backend, model] = Jason.decode!(target)
          %{"backend" => backend, "model" => model}
        end),
      "capability" => "standard",
      "residency" => "any",
      "strategy" => %{"module" => "Ixway.Gateway.Routing.Declared", "opts" => %{}},
      "mode" => "shadow",
      "pin" => true,
      "latency" => latency
    }
end
