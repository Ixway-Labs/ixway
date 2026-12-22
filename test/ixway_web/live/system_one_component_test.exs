defmodule IxwayWeb.SystemOneComponentTest do
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import IxwayWeb.ConfigureReview, only: [save_review: 1]
  use Oban.Testing, repo: Ixway.Repo
  alias Ixway.Execution.Project
  alias Ixway.Operator.{Settings, SettingsCache, SystemOneProfiles}
  alias Ixway.Routing.Intelligence.{Billing, Config}
  setup :register_and_log_in_user

  setup do
    old = :ets.lookup(SettingsCache.table(), Config.setting())
    :ets.delete(SettingsCache.table(), Config.setting())

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), Config.setting())
      Enum.each(old, &:ets.insert(SettingsCache.table(), &1))
    end)

    :ok
  end

  test "judge deletion stages, discards and saves without inference", %{conn: conn} do
    assert {:ok, _} =
             SystemOneProfiles.save(
               SystemOneProfiles.draft(%{"provider" => "typesafe"}, SystemOneProfiles.defaults())
               |> Map.put("name", "remove-me"),
               nil
             )

    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=judges")
    view |> element("[phx-click=delete_judge]") |> render_click()
    assert {:ok, _} = Config.fetch("remove-me")
    render_click(view, "discard_draft")
    assert {:ok, _} = Config.fetch("remove-me")
    view |> element("[phx-click=delete_judge]") |> render_click()
    view |> element("#review-bar-review") |> render_click()
    assert has_element?(view, "#review-changes", "Delete judge remove-me")
    save_review(view)
    assert {:error, _} = Config.fetch("remove-me")
    refute has_element?(view, "[phx-click=delete_judge]")
    refute_enqueued(worker: Ixway.Routing.Intelligence.Worker)
  end

  test "evaluation evidence loads after connect, off the page render", %{conn: conn} do
    html = conn |> get(~p"/configure/routing?tab=judges") |> html_response(200)
    assert html =~ "Evaluation evidence loads once the page connects."
    refute html =~ "system-one-evidence-table"

    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=judges")
    render_async(view)
    assert has_element?(view, "#system-one-evidence-table")
    assert has_element?(view, "#system-one-evidence", "0 recent evaluations")
  end

  test "a new judge starts unconfigured and lists the hosted vendor as one option", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=judges")
    view |> element("#system-one-new-judge") |> render_click()

    assert has_element?(view, "#judge_provider input[value=endpoint][checked]")
    assert has_element?(view, "#judge_provider input[value=typesafe]:not([checked])")
    assert has_element?(view, "#judge_provider input[value=cloudflare]:not([checked])")
    assert has_element?(view, "#judge_model[value='']")
    assert has_element?(view, "#judge_base_url[value='']")
    assert has_element?(view, "#judge_credential_kind input[value=none][checked]")

    view |> form("#system-one-judge-form", judge: %{"name" => "blank-judge"}) |> render_change()
    save_review(view)

    assert render(view) =~ "Enter an HTTP(S) endpoint origin"
    assert {:error, :profile_unavailable} = Config.fetch("blank-judge")
  end

  test "operator saves, edits and disables a judge without triggering inference", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=judges")
    assert has_element?(view, "#system-one-setup", "No judges configured")
    assert has_element?(view, "#system-one-setup button#system-one-new-judge", "Add judge")

    params =
      SystemOneProfiles.draft(%{"provider" => "typesafe"}, SystemOneProfiles.defaults())
      |> Map.put("name", "test-judge")
      |> Map.drop([
        "credential",
        "rates",
        "cards",
        "account_id",
        "return_meta",
        "resource_key" | durations()
      ])

    new_judge(view)
    view |> form("#system-one-judge-form", judge: params) |> render_change()
    assert has_element?(view, "#review-bar")
    assert {:error, _} = Config.fetch("test-judge")
    assert has_element?(view, "dialog#system-one-create-judge")
    assert has_element?(view, "button#system-one-new-judge")
    view |> form("#system-one-judge-form", judge: params) |> render_submit(%{"review" => "true"})
    assert has_element?(view, "dialog#review-dialog")
    refute has_element?(view, "dialog#system-one-create-judge")
    view |> element("#review-dialog-cancel") |> render_click()
    assert has_element?(view, "#system-one-create-judge input[value=test-judge]")
    view |> element("#system-one-create-judge-cancel") |> render_click()
    refute has_element?(view, "dialog#system-one-create-judge")
    refute has_element?(view, "#review-bar")
    new_judge(view)
    view |> form("#system-one-judge-form", judge: params) |> render_change()
    html = save_review(view)
    assert has_element?(view, "#system-one-judges", "test-judge"), html

    # A judge's row opens its editor (a click on the row, Enter, or its
    # name's button); Edit is also named in the row's ⋯ menu.
    encoded = Base.url_encode64("test-judge", padding: false)
    menu = "#judge-menu-" <> encoded

    assert has_element?(
             view,
             "#system-one-judges-row-#{encoded} button[data-row-link]",
             "test-judge"
           )

    assert has_element?(view, "#{menu} [role=menu] [role=menuitem][phx-click=edit_judge]", "Edit")
    refute has_element?(view, "#{menu} button:not([role=menuitem]):not([aria-haspopup])")

    grid = IxwayWeb.GridHelpers.grid_id(view, "system-one-judges")
    assert Masu.Test.activate_row(view, grid, encoded) == :ok
    assert_push_event(view, "ix:row-event", %{id: "system-one-judges", js: js})

    assert [["push", %{"event" => "edit_judge", "value" => %{"name" => "test-judge"}}]] =
             Jason.decode!(js) |> Enum.map(fn [op, args] -> [op, Map.delete(args, "target")] end)

    view
    |> element("#system-one-judges-row-#{encoded} button[data-row-link]")
    |> render_click()

    assert has_element?(view, "#system-one-judge-editor", "Judge test-judge")
    view |> element("#system-one-close") |> render_click()
    refute has_element?(view, "#system-one-judge-editor")

    {:ok, tariffs, _} = live(conn, ~p"/configure/pricing?tab=tariffs")
    tariffs |> element("#route-tariff-add") |> render_click()

    assert has_element?(
             tariffs,
             "#route-tariff-form option",
             "system_one:test-judge/jev-1.13.0"
           )

    assert {:ok, profile} = Config.fetch("test-judge")
    assert profile["credential"] == %{"env" => "JEV_API_KEY"}
    view |> element("button[phx-click=edit_judge][phx-value-name=test-judge]") |> render_click()
    assert has_element?(view, "#system-one-judge-editor #judge_enabled[checked]")
    view |> form("#system-one-judge-form", judge: %{"enabled" => "false"}) |> render_change()
    assert has_element?(view, "#system-one-judges", "changed")
    save_review(view)
    assert {:ok, %{"enabled" => false}} = Config.fetch("test-judge")
    assert has_element?(view, "#system-one-evidence-table")
    refute_enqueued(worker: Ixway.Routing.Intelligence.Worker)
  end

  test "typed judgment charges open in the existing request inspector", %{conn: conn} do
    profile =
      Config.with_defaults(%{"provider" => "typesafe"})
      |> Map.put("rates", %{"input" => "0.042", "output" => "0", "source" => "fixture"})

    id =
      Billing.emit(
        %{profile_revision: "fixture", purpose: "answer"},
        profile,
        {:ok,
         %{
           "model" => profile["model"],
           "request_id" => "fixture-upstream",
           "usage" => %{"input_tokens" => 100, "output_tokens" => 0}
         }},
        DateTime.utc_now()
      )

    Ixway.Observe.sync()
    on_exit(fn -> Ixway.Observe.sync() end)
    {:ok, view, _html} = live(conn, ~p"/requests/#{id}")
    assert has_element?(view, "#request-route-strip", "jev-1.13.0")
    # The basis reads in words; the stored token stays on hover.
    assert has_element?(
             view,
             ~s(#panel-overview span[title="system_one_declared"]),
             "Declared route rate"
           )
  end

  test "Cloudflare is an explicit judge option and saving it does not authorize a call", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=judges")
    new_judge(view)
    assert has_element?(view, "#judge_provider input[value=cloudflare]")

    view
    |> form("#system-one-judge-form", judge: %{"provider" => "cloudflare"})
    |> render_change()

    params = %{
      "name" => "clef-test",
      "model" => "clef-flash",
      "account_id" => String.duplicate("a", 32),
      "credential_name" => "CLOUDFLARE_API_TOKEN"
    }

    view |> form("#system-one-judge-form", judge: params) |> render_change()
    save_review(view)
    assert {:ok, profile} = Config.fetch("clef-test")
    assert profile["provider"] == "cloudflare"
    assert profile["model"] == "clef-flash"
    assert profile["credential"] == %{"env" => "CLOUDFLARE_API_TOKEN"}
    refute_enqueued(worker: Ixway.Routing.Intelligence.Worker)
  end

  test "a typed credential is never kept: not echoed, not staged, not saved", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=judges")
    new_judge(view)
    refute has_element?(view, "input[type=password]")

    render_change(view |> element("#system-one-judge-form"), %{
      "judge" => %{"name" => "bad name", "credential_value" => "fixture-secret-never-echo"}
    })

    refute render(view) =~ "fixture-secret-never-echo"
    assert has_element?(view, "#system-one-save-errors", "Connection name")

    view |> element("#review-bar-review") |> render_click()
    refute render(view) =~ "fixture-secret-never-echo"
  end

  test "Cloudflare onboarding derives the endpoint and saves from the visible form", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=judges")
    new_judge(view)

    view
    |> form("#system-one-judge-form", judge: %{"provider" => "cloudflare"})
    |> render_change()

    assert has_element?(view, "#judge_model input[value=clef][checked]")
    assert has_element?(view, "#judge_credential_env[value=CLOUDFLARE_API_TOKEN]")
    assert has_element?(view, "#judge_account_id")

    account = String.duplicate("b", 32)

    view
    |> form("#system-one-judge-form", judge: %{"name" => "onboarded", "account_id" => account})
    |> render_change()

    save_review(view)

    assert has_element?(view, "#system-one-judges", "onboarded")
    assert {:ok, profile} = Config.fetch("onboarded")
    assert profile["base_url"] == "https://api.cloudflare.com/client/v4/accounts/#{account}/ai"
    refute_enqueued(worker: Ixway.Routing.Intelligence.Worker)

    view |> element("button[phx-click=edit_judge][phx-value-name=onboarded]") |> render_click()
    assert has_element?(view, "#judge_account_id[value='#{account}']")
    view |> form("#system-one-judge-form", judge: %{"model" => "clef-flash"}) |> render_change()
    save_review(view)
    assert {:ok, %{"model" => "clef-flash"}} = Config.fetch("onboarded")
  end

  test "a refusal is explained beside the field and at Save, and the draft is kept", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=judges")
    new_judge(view)

    view
    |> form("#system-one-judge-form", judge: %{"provider" => "cloudflare"})
    |> render_change()

    view
    |> form("#system-one-judge-form", judge: %{"name" => "invalid-account"})
    |> render_change()

    assert has_element?(view, "#system-one-save-errors", "Account ID")
    save_review(view)
    assert has_element?(view, "#review-dialog", "Not saved")
    view |> element("#review-dialog-cancel") |> render_click()
    assert has_element?(view, "#system-one-judge-editor")
    refute has_element?(view, "#system-one-judges", "invalid-account")
  end

  test "save reports missing stored credentials and duplicate names", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=judges")
    new_judge(view)

    view
    |> form("#system-one-judge-form", judge: %{"name" => "missing-secret"})
    |> render_change()

    render_change(view |> element("#system-one-judge-form"), %{
      "judge" => %{"credential_kind" => "secret", "credential_name" => "absent"}
    })

    save_review(view)
    assert has_element?(view, "#review-dialog", "Store the referenced credential")
    view |> element("#review-dialog-cancel") |> render_click()

    view
    |> form("#system-one-judge-form", judge: %{"credential_kind" => "env"})
    |> render_change()

    render_change(view |> element("#system-one-judge-form"), %{
      "judge" => %{"credential_name" => "JEV_API_KEY"}
    })

    save_review(view)
    assert has_element?(view, "#system-one-judges", "missing-secret")
    assert has_element?(view, "#system-one-judge-editor", "Judge missing-secret")

    view |> element("#system-one-close") |> render_click()
    new_judge(view)

    view
    |> form("#system-one-judge-form", judge: %{"name" => "missing-secret"})
    |> render_change()

    save_review(view)
    assert has_element?(view, "#review-dialog", "Choose Edit")
  end

  test "client keys are searchable beyond 256 and selection survives paging and filtering", %{
    conn: conn
  } do
    now = DateTime.utc_now(:second)
    project = Project.default_id()

    keys =
      for n <- 1..260 do
        %{
          id: Ecto.UUID.generate(),
          name: "judge-client-#{String.pad_leading(to_string(n), 3, "0")}",
          key_hash: :crypto.strong_rand_bytes(32),
          project_id: project,
          status: "active",
          inserted_at: now,
          updated_at: now
        }
      end

    Ixway.Repo.insert_all(Ixway.Gateway.Key, keys)
    first = hd(keys)
    last = List.last(keys)
    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=judges")
    new_judge(view)

    view
    |> form("#system-one-judge-form",
      judge: %{"name" => "key-picker", "api_key_ids" => [first.id]}
    )
    |> render_change()

    view |> element("#system-one-key-picker button[phx-value-direction=next]") |> render_click()
    refute has_element?(view, "#judge-key-#{first.id}")
    assert has_element?(view, "#system-one-key-picker input[type=hidden][value='#{first.id}']")

    view |> form("#system-one-judge-form", key_search: "judge-client-260") |> render_change()
    assert has_element?(view, "#judge-key-#{last.id}")

    view
    |> form("#system-one-judge-form",
      judge: %{"api_enabled" => "true", "api_key_ids" => [first.id, last.id]}
    )
    |> render_change()

    save_review(view)

    assert {:ok, profile} = Config.fetch("key-picker")
    assert Enum.sort(profile["api_key_ids"]) == Enum.sort([first.id, last.id])

    view |> element("button[phx-click=edit_judge][phx-value-name=key-picker]") |> render_click()
    view |> form("#system-one-judge-form", key_search: "judge-client-001") |> render_change()
    assert has_element?(view, "#judge-key-#{first.id}[checked]")
    view |> form("#system-one-judge-form", judge: %{"api_key_ids" => [""]}) |> render_change()
    save_review(view)
    assert {:ok, %{"api_key_ids" => []}} = Config.fetch("key-picker")
  end

  test "invalid collapsed settings explain the problem and a corrected save succeeds", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=judges")
    new_judge(view)
    refute has_element?(view, "#system-one-save")

    view
    |> form("#system-one-judge-form", judge: %{"name" => "limits", "max_concurrent" => "0"})
    |> render_change()

    assert has_element?(view, "#system-one-save-errors", "Concurrent calls")
    refute has_element?(view, "#system-one-judges", "limits")
    view |> form("#system-one-judge-form", judge: %{"max_concurrent" => "2"}) |> render_change()

    refute has_element?(view, "#system-one-save-errors"),
           render(element(view, "#system-one-judge-editor"))

    save_review(view)
    assert has_element?(view, "#system-one-judges", "limits")
  end

  test "a stored secret is chosen by name from the vault, with a link to store a new one", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=judges")
    new_judge(view)

    view
    |> form("#system-one-judge-form", judge: %{"credential_kind" => "secret"})
    |> render_change()

    assert has_element?(view, "#judge_credential_name-picker[phx-hook=IxwayPicker]")
    assert has_element?(view, ".ix-field:has(#judge_credential_name) a", "Store a new secret")
  end

  test "durations post a number and a unit, and are stored in milliseconds", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=judges")
    new_judge(view)

    params =
      SystemOneProfiles.draft(%{"provider" => "typesafe"}, SystemOneProfiles.defaults())
      |> Map.drop([
        "credential",
        "rates",
        "cards",
        "account_id",
        "original_name",
        "return_meta",
        "resource_key" | durations()
      ])
      |> Map.merge(%{"name" => "durations", "timeout_ms" => "4", "timeout_ms_unit" => "s"})

    view |> form("#system-one-judge-form", judge: params) |> render_change()
    save_review(view)
    assert {:ok, %{"timeout_ms" => 4000}} = Config.fetch("durations")
  end

  test "imported cards seed a draft from a non-System-One route without changing saved policy", %{
    conn: conn
  } do
    install_card_topology()

    manual = %{
      "backend" => "card-local",
      "model" => "model/a",
      "description" => "Operator override"
    }

    params =
      SystemOneProfiles.draft(%{"provider" => "typesafe"}, SystemOneProfiles.defaults())
      |> Map.merge(%{"name" => "card-judge", "cards_json" => Jason.encode!([manual])})

    assert {:ok, _} = SystemOneProfiles.save(params, nil)
    assert {:ok, saved} = Config.fetch("card-judge")
    saved_revision = Config.fingerprint(saved)

    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=judges")
    view |> element("button[phx-click=edit_judge][phx-value-name=card-judge]") |> render_click()
    assert has_element?(view, "#judge_cards_intent option[value='ixway/imported']")

    view
    |> form("#system-one-judge-form",
      judge: %{"cards_intent" => "ixway/imported", "threshold" => "0.95"}
    )
    |> render_change()

    view |> element("#system-one-import-model-cards") |> render_click()
    assert has_element?(view, "#review-bar")
    assert has_element?(view, "#system-one-setup [role=status]", "Added 1 imported model cards")
    assert has_element?(view, "#system-one-setup [role=status]", "card-local/model/c")
    assert has_element?(view, "#judge_threshold[value='0.95']")
    assert has_element?(view, "#judge_cards_json", "Operator override")
    assert has_element?(view, "#judge_cards_json", "Imported coding description")
    assert has_element?(view, "#judge_cards_json", "llmdb:fixture:model/b")
    assert has_element?(view, "#judge_cards_json", "sha256:fixture-b")
    assert {:ok, ^saved} = Config.fetch("card-judge")
    assert Ixway.Repo.aggregate(Ixway.Routing.Intelligence.Judgment, :count) == 0
    refute_enqueued(worker: Ixway.Routing.Intelligence.Worker)

    save_review(view)
    assert {:ok, updated} = Config.fetch("card-judge")
    assert updated["threshold"] == 0.95
    assert [^manual, imported] = updated["cards"]
    assert imported["model"] == "model/b"
    assert imported["evidence_ref"] == "llmdb:fixture:model/b"
    refute Config.fingerprint(updated) == saved_revision
    refute_enqueued(worker: Ixway.Routing.Intelligence.Worker)
  end

  test "invalid card JSON is kept visible when an import is declined", %{conn: conn} do
    install_card_topology()
    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=judges")
    new_judge(view)

    view
    |> form("#system-one-judge-form",
      judge: %{
        "name" => "unsaved",
        "cards_intent" => "ixway/imported",
        "cards_json" => "{not-json"
      }
    )
    |> render_change()

    view |> element("#system-one-import-model-cards") |> render_click()
    assert has_element?(view, "#judge_cards_json", "{not-json")
    assert has_element?(view, "#judge_name[value=unsaved]")
    assert has_element?(view, "#system-one-setup [role=alert]", "draft is unchanged")
    assert Config.profiles() == %{}
    refute_enqueued(worker: Ixway.Routing.Intelligence.Worker)
  end

  # The blank judge names no vendor; these fixtures use the hosted option.
  defp new_judge(view) do
    view |> element("#system-one-new-judge") |> render_click()
    view |> form("#system-one-judge-form", judge: %{"provider" => "typesafe"}) |> render_change()
  end

  # Durations render in their largest exact unit; posting stored milliseconds
  # beside that unit would state another value.
  defp durations, do: ~w(max_age_ms timeout_ms max_queue_age_ms)

  defp install_card_topology do
    old = :ets.lookup(SettingsCache.table(), "gateway.topology")

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      Enum.each(old, &:ets.insert(SettingsCache.table(), &1))
      Ixway.Gateway.Registry.reload()
    end)

    card = fn suffix ->
      %{
        "description" => "Imported coding description #{suffix}",
        "evidence_ref" => "llmdb:fixture:model/#{suffix}",
        "revision" => "sha256:fixture-#{suffix}"
      }
    end

    targets =
      for suffix <- ~w(a b c), do: %{"backend" => "card-local", "model" => "model/#{suffix}"}

    declarations =
      for suffix <- ~w(a b c),
          do: %{
            "backend" => "card-local",
            "model" => "model/#{suffix}",
            "class" => "standard",
            "capabilities" => ["completion"]
          }

    model_cards =
      for suffix <- ~w(a b c),
          do: %{
            "backend" => "card-local",
            "model" => "model/#{suffix}",
            "card" => if(suffix == "c", do: nil, else: card.(suffix))
          }

    assert {:ok, _} =
             Settings.put("gateway.topology", %{
               "backends" => [
                 %{
                   "id" => "card-local",
                   "dialect" => "openai_chat",
                   "engine" => "ollama",
                   "base_url" => "http://127.0.0.1:1",
                   "auth" => "none",
                   "models" => Enum.map(targets, & &1["model"])
                 }
               ],
               "intents" => [
                 %{"name" => "ixway/imported", "capability" => "standard", "targets" => targets}
               ],
               "declared_capabilities" => declarations,
               "model_cards" => model_cards
             })

    Ixway.Gateway.Registry.reload()
  end
end
