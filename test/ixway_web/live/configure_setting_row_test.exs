defmodule IxwayWeb.ConfigureSettingRowTest do
  # ADR-0248 decisions 3 and 4 through the page: a row posts its control's
  # value in the stored unit, says why it is disabled before anyone clicks,
  # and lists its recent changes with Restore as a checked write.
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures
  import IxwayWeb.ConfigureReview

  alias Ixway.Accounts.UserToken
  alias Ixway.Operator.{Setting, SettingChange, Settings, SettingsCache}
  alias Ixway.Repo

  @keys ~w(gateway.admission.max_in_flight retention.raw_capture_days gateway.max_body_bytes
           tail.max_events gateway.max_capture_bytes gateway.raw_capture retention.ledger_days routing.batches_enabled)

  setup do
    on_exit(fn -> Enum.each(@keys, &SettingsCache.delete/1) end)
  end

  defp signed_in(conn, role) do
    user = user_fixture(%{role: role})
    %{conn: log_in_user(conn, user), user: user}
  end

  # Verified and last active twenty minutes ago: past the sliding window.
  defp expire(user) do
    Repo.update_all(from(t in UserToken, where: t.user_id == ^user.id),
      set: [authenticated_method: "magic_link", mfa_verified_at: nil]
    )
  end

  # Changes are stamped to the second; spread them so newest-first is defined.
  defp put_later(key, value, user_id) do
    age(key)

    {:ok, _} = Settings.put(key, value, user_id, "test")
  end

  defp age(key) do
    Repo.update_all(
      from(c in SettingChange,
        where: c.setting_key == ^key,
        update: [set: [inserted_at: fragment("? - interval '60 seconds'", c.inserted_at)]]
      ),
      []
    )
  end

  defp changes(key),
    do:
      Repo.all(
        from c in SettingChange, where: c.setting_key == ^key, order_by: [asc: c.inserted_at]
      )

  describe "guide links" do
    setup %{conn: conn}, do: signed_in(conn, "owner")

    test "a row whose key the guide explains links to that section", %{conn: conn} do
      section = Ixway.Docs.for_key("gateway.admission.max_in_flight")
      assert section.id == "instance#admission"

      {:ok, view, _} = live(conn, ~p"/configure/instance?tab=system")

      assert has_element?(
               view,
               ~s(#setting-gateway-admission-max_in_flight a#setting-gateway-admission-max_in_flight-guide[href="/docs/instance#admission"]),
               "Guide"
             )
    end

    test "a secret row stores a new secret in Access › Secrets", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/instance?tab=integrations")

      href = IxwayWeb.Configure.tab_path("access", "secrets", secret: "new")

      assert has_element?(
               view,
               ~s(#setting-metrics-scrape_token_secret a[href="#{href}"]),
               "Store a new secret"
             )
    end
  end

  describe "controls post the stored value" do
    setup %{conn: conn}, do: signed_in(conn, "owner")

    test "automatic batch acceptance can be explicitly turned off and restored", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/routing?tab=advanced")
      row = "#setting-routing-batches_enabled"
      assert has_element?(view, row <> " option[value=automatic][selected]")

      view |> form(row, setting: %{value: "false"}) |> render_change()
      assert has_element?(view, row <> " option[value=false][selected]")
      save_review(view)
      assert {:ok, %{value: false, source: :store}} = Settings.resolve("routing.batches_enabled")

      view |> form(row, setting: %{value: "automatic"}) |> render_change()
      assert has_element?(view, row <> " option[value=automatic][selected]")
      save_review(view)
      assert {:ok, %{source: :default}} = Settings.resolve("routing.batches_enabled")
    end

    test "No limit stores infinity and a number stores the number, without typing either word",
         %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/instance?tab=system")
      refute has_element?(view, "#setting-gateway-admission-max_in_flight input[type=text]")
      assert has_element?(view, "#value-gateway-admission-max_in_flight[type=number]")

      view
      |> form("#setting-gateway-admission-max_in_flight", setting: %{value_none: "true"})
      |> render_submit()

      save_review(view)

      assert Settings.value!("gateway.admission.max_in_flight") == :infinity
      assert has_element?(view, "#value-gateway-admission-max_in_flight-none[checked]")
      refute render(view) =~ ~s(value="infinity")

      view
      |> form("#setting-gateway-admission-max_in_flight",
        setting: %{value: "512", value_none: "false"}
      )
      |> render_submit()

      save_review(view)

      assert Settings.value!("gateway.admission.max_in_flight") == 512
      refute has_element?(view, "#value-gateway-admission-max_in_flight-none[checked]")
      assert has_element?(view, "#value-gateway-admission-max_in_flight[value='512']")
    end

    test "a size typed in MiB is stored in bytes", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/instance?tab=system")

      view
      |> form("#setting-gateway-max_body_bytes", setting: %{value: "16", value_unit: "MiB"})
      |> render_submit()

      save_review(view)

      assert Settings.value!("gateway.max_body_bytes") == 16 * 1_048_576
    end

    test "a value that is not a whole number of the stored unit is refused in words",
         %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/data")

      view
      |> form("#setting-retention-raw_capture_days",
        setting: %{value: "0.5"}
      )
      |> render_submit()

      assert has_element?(
               view,
               "#stage-error-retention-raw_capture_days",
               "Not staged: enter a whole number of days"
             )

      refute has_element?(view, "#review-bar")
      refute Repo.get(Setting, "retention.raw_capture_days")
    end
  end

  describe "disabled with a reason, before the click" do
    test "a role without the setting's capability sees why, and a forged save still refuses",
         %{conn: conn} do
      %{conn: conn} = signed_in(conn, "security_admin")
      {:ok, view, _} = live(conn, ~p"/configure/data")

      # Privacy is the security admin's own; the capture size is a gateway knob.
      refute has_element?(view, "#blocked-gateway-raw_capture")
      assert has_element?(view, "#value-gateway-max_capture_bytes[disabled]")

      assert has_element?(
               view,
               "#blocked-gateway-max_capture_bytes",
               "Needs Gateway configuration"
             )

      render_submit(view, "stage_setting", %{
        "setting" => %{"key" => "gateway.max_capture_bytes", "value" => "1024", "revision" => "0"}
      })

      save_review(view)

      assert has_element?(view, "#review-refused-gateway-max_capture_bytes")
      refute Repo.get(Setting, "gateway.max_capture_bytes")
    end

    test "a lapsed sign-in disables every row with one line saying so", %{conn: conn} do
      %{conn: conn, user: user} = signed_in(conn, "owner")
      expire(user)
      {:ok, view, _} = live(conn, ~p"/configure/instance?tab=system")

      assert has_element?(view, "#value-tail-max_events[disabled]")
      assert has_element?(view, "#blocked-tail-max_events", "Sign in again to edit")
      refute has_element?(view, "#setting-tail-max_events button", "Save")
    end

    test "an environment-held setting names its variable", %{conn: conn} do
      %{conn: conn} = signed_in(conn, "owner")
      System.put_env("IXWAY_TAIL_MAX_EVENTS", "300")
      on_exit(fn -> System.delete_env("IXWAY_TAIL_MAX_EVENTS") end)

      {:ok, view, _} = live(conn, ~p"/configure/instance?tab=system")

      assert has_element?(
               view,
               "#blocked-tail-max_events",
               "Set by IXWAY_TAIL_MAX_EVENTS in the environment"
             )

      assert has_element?(view, "#setting-tail-max_events .ix-tag", "managed by environment")
    end
  end

  describe "row anatomy" do
    setup %{conn: conn}, do: signed_in(conn, "owner")

    test "a row shows its change state and author without scope badges", %{
      conn: conn,
      user: user
    } do
      {:ok, _} = Settings.put("tail.max_events", 300, user.id, "test")
      {:ok, view, _} = live(conn, ~p"/configure/instance?tab=system")

      refute has_element?(view, ".ix-setting .ix-scope")
      assert has_element?(view, "#setting-tail-max_events .ix-tag.is-changed", "changed")
      refute has_element?(view, "#setting-tail-flush_ms .ix-tag.is-changed")
      assert has_element?(view, "#changed-tail-max_events", user.email)
      assert has_element?(view, "#setting-observe-batch_size .ix-tag", "applies after restart")

      {:ok, signin, _} = live(conn, ~p"/configure/access?tab=signin")
      assert has_element?(signin, "#setting-security-require_mfa_for_all_roles")
      refute has_element?(signin, ".ix-setting .ix-scope")
    end

    test "a row's other acts are named items in its ⋯ menu, with no Details & reset", %{
      conn: conn,
      user: user
    } do
      {:ok, _} = Settings.put("tail.max_events", 300, user.id, "test")
      {:ok, view, html} = live(conn, ~p"/configure/instance?tab=system")

      refute html =~ "Details &amp; reset"
      refute has_element?(view, "#setting-tail-max_events details")
      refute has_element?(view, "#setting-tail-max_events code", "tail.max_events")

      menu = "#setting-tail-max_events-menu [popover][role=menu]"
      assert has_element?(view, "#{menu} button#reset-tail-max_events", "Reset to default")
      assert has_element?(view, "#{menu} button#history-tail-max_events-toggle", "History")
      assert has_element?(view, "#history-tail-max_events.hidden .ix-history-row")

      # The guide stays on the row, outside the menu.
      assert has_element?(
               view,
               "#setting-gateway-admission-max_in_flight .ix-setting-head > a#setting-gateway-admission-max_in_flight-guide"
             )

      # A row with nothing beyond its control carries no empty menu.
      refute has_element?(view, "#setting-tail-flush_ms-menu")
    end

    test "a document setting shows its example from the ⋯ menu", %{conn: conn} do
      Ixway.SettingsFixtures.local_provider!()
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")

      assert has_element?(
               view,
               "#setting-routing-profiles-menu button#example-routing-profiles-toggle",
               "Show example"
             )

      assert has_element?(view, "#example-routing-profiles.hidden pre", "ttft_ms")
    end

    test "a label carries no unit its control already shows" do
      for setting <- Settings.definitions() do
        if setting.control.control in [:duration, :bytes] do
          refute setting.label =~ ~r/\((ms|bytes|seconds|minutes|hours|days)\)/, setting.key
        end

        refute setting.description =~ "Accepts infinity", setting.key
      end
    end

    test "no boolean is a select and no row offers infinity as text", %{conn: conn} do
      for path <- [~p"/configure/data", ~p"/configure/instance?tab=system"] do
        {:ok, view, html} = live(conn, path)
        refute html =~ ~s(<option value="true">)
        refute html =~ ~s(<option value="infinity">)
        assert has_element?(view, "[data-setting-row][data-control=toggle] input.toggle")
      end
    end
  end

  describe "no editor outside the settings rows draws a long list as a select" do
    setup %{conn: conn}, do: signed_in(conn, "owner")

    test "the Access page and the provider editor", %{conn: conn} do
      {:ok, access, _} = live(conn, ~p"/configure/access")
      assert_short_selects(render(access), "access")

      {:ok, backends, _} = live(conn, ~p"/configure/providers?tab=local")
      backends |> element("#new-provider") |> render_click()
      backends |> element("#new-provider-all-fields") |> render_click()
      assert has_element?(backends, "#provider_provider-picker[phx-hook=IxwayPicker] select")
      assert has_element?(backends, "#provider_engine-picker[phx-hook=IxwayPicker] select")
      assert_short_selects(render(backends), "provider editor")
    end
  end

  defp assert_short_selects(html, page) do
    for select <- html |> LazyHTML.from_fragment() |> LazyHTML.query("select") do
      values = select |> LazyHTML.query("option") |> LazyHTML.attribute("value")
      name = select |> LazyHTML.attribute("name") |> List.first()
      [id] = LazyHTML.attribute(select, "id")

      assert html
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("[phx-hook=IxwayPicker] > select##{id}")
             |> Enum.count() == 1,
             "#{page}: #{name} needs the shared picker bridge"

      refute Enum.sort(values -- [""]) == ["false", "true"], "#{page}: #{name} is on/off"
    end
  end

  describe "History and Restore" do
    setup %{conn: conn}, do: signed_in(conn, "owner")

    test "lists a setting's changes, newest first, and restores an older value as a checked write",
         %{conn: conn, user: user} do
      put_later("tail.max_events", 300, user.id)
      put_later("tail.max_events", 700, user.id)
      [first, second] = changes("tail.max_events")

      {:ok, view, _} = live(conn, ~p"/configure/instance?tab=system")
      assert has_element?(view, "#history-tail-max_events-#{second.id}", "300 → 700")
      assert has_element?(view, "#history-tail-max_events-#{second.id}", "current")
      refute has_element?(view, "#restore-tail-max_events-#{second.id}")

      view |> element("#restore-tail-max_events-#{first.id}") |> render_click()

      assert Settings.value!("tail.max_events") == 300
      # Existing changes and Restore may share a second; identify the new
      # append by identity rather than PostgreSQL's order for tied timestamps.
      assert [restored] =
               Enum.reject(changes("tail.max_events"), &(&1.id in [first.id, second.id]))

      assert restored.source == "settings_restore"
      assert restored.changed_by_id == user.id
      assert restored.new_value == %{"value" => 300}
    end

    test "restoring a reset entry resets the setting", %{conn: conn, user: user} do
      put_later("tail.max_events", 300, user.id)

      age("tail.max_events")

      {:ok, _} = Settings.reset("tail.max_events", user.id, "test")
      put_later("tail.max_events", 900, user.id)
      reset = Enum.at(changes("tail.max_events"), 1)

      {:ok, view, _} = live(conn, ~p"/configure/instance?tab=system")
      assert has_element?(view, "#history-tail-max_events-#{reset.id}", "reset to default")
      view |> element("#restore-tail-max_events-#{reset.id}") |> render_click()

      refute Repo.get(Setting, "tail.max_events")
    end

    test "a change from another setting restores nothing", %{conn: conn, user: user} do
      {:ok, _} = Settings.put("gateway.max_body_bytes", 1024, user.id, "test")
      [foreign] = changes("gateway.max_body_bytes")
      {:ok, _} = Settings.put("tail.max_events", 300, user.id, "test")

      {:ok, view, _} = live(conn, ~p"/configure/instance?tab=system")

      html =
        render_click(view, "restore_setting", %{
          "key" => "tail.max_events",
          "change" => foreign.id,
          "revision" => to_string(Settings.revision("tail.max_events"))
        })

      assert html =~ "was not restored"
      assert Settings.value!("tail.max_events") == 300
    end
  end

  describe "Restore is refused for a viewer who may not change the setting" do
    test "a role without the capability: the button is disabled and a forged event refuses",
         %{conn: conn} do
      {:ok, _} = Settings.put("gateway.max_capture_bytes", 2048, nil, "test")
      {:ok, _} = Settings.put("gateway.max_capture_bytes", 4096, nil, "test")
      [first, _] = changes("gateway.max_capture_bytes")

      %{conn: conn} = signed_in(conn, "security_admin")
      {:ok, view, _} = live(conn, ~p"/configure/data")
      assert has_element?(view, "#restore-gateway-max_capture_bytes-#{first.id}[disabled]")

      render_click(view, "restore_setting", %{
        "key" => "gateway.max_capture_bytes",
        "change" => first.id,
        "revision" => to_string(Settings.revision("gateway.max_capture_bytes"))
      })

      assert Settings.value!("gateway.max_capture_bytes") == 4096
      assert length(changes("gateway.max_capture_bytes")) == 2
    end

    test "a lapsed sign-in: a forged restore is refused", %{conn: conn} do
      %{conn: conn, user: user} = signed_in(conn, "owner")
      {:ok, _} = Settings.put("tail.max_events", 300, user.id, "test")
      {:ok, _} = Settings.put("tail.max_events", 700, user.id, "test")
      [first, _] = changes("tail.max_events")
      {:ok, view, _} = live(conn, ~p"/configure/instance?tab=system")
      expire(user)

      render_click(view, "restore_setting", %{
        "key" => "tail.max_events",
        "change" => first.id,
        "revision" => to_string(Settings.revision("tail.max_events"))
      })

      assert Settings.value!("tail.max_events") == 700
    end
  end
end
