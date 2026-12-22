defmodule IxwayWeb.ExtractionDecisionsComponentTest do
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  import Phoenix.LiveViewTest
  import IxwayWeb.ConfigureReview
  alias Ixway.Accounts.Scope
  alias Ixway.AccountsFixtures
  alias Ixway.Execution.Project
  alias Ixway.Gateway.Keys
  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.Decisions
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Repo
  alias Ixway.Routing.Intelligence.{Config, Judgment}
  alias IxwayWeb.Configure.CategoriesChange
  setup :register_and_log_in_user

  setup do
    keys = [Config.setting(), Decisions.setting()]
    old = Map.new(keys, &{&1, :ets.lookup(SettingsCache.table(), &1)})
    old_backend = Application.get_env(:ixway, Extract)
    Application.put_env(:ixway, Extract, backend: Ixway.ExtractStubBackend)
    Enum.each(keys, &:ets.delete(SettingsCache.table(), &1))

    on_exit(fn ->
      if old_backend,
        do: Application.put_env(:ixway, Extract, old_backend),
        else: Application.delete_env(:ixway, Extract)

      Enum.each(keys, fn k ->
        :ets.delete(SettingsCache.table(), k)
        Enum.each(old[k], &:ets.insert(SettingsCache.table(), &1))
      end)
    end)

    :ok
  end

  defp connection!(name \\ "jev-extraction"),
    do:
      {:ok, _} =
        Settings.put(Config.setting(), %{
          name => Config.with_defaults(%{"provider" => "typesafe"})
        })

  defp choose(view, params),
    do: view |> form("#categories-form", categories: params) |> render_change()

  test "the labeling model is the default source and shows no System One fields", %{conn: conn} do
    connection!()
    {:ok, view, _} = live(conn, ~p"/configure/intelligence?tab=categories")

    assert has_element?(view, "#categories-source input[value=labeling][checked]")
    refute has_element?(view, "#categories-connection")
    refute has_element?(view, "#categories-keys")
    refute has_element?(view, "#categories-retry")
    refute has_element?(view, "#categories-form input[name*=epoch]")
    refute has_element?(view, "#categories-panel", "rial")
  end

  test "choosing System One shows the connection and saves through the review bar", %{
    conn: conn
  } do
    connection!()
    {:ok, view, _} = live(conn, ~p"/configure/intelligence?tab=categories")

    choose(view, %{source: "system_one"})

    assert has_element?(
             view,
             "#categories-connection option[value=jev-extraction]",
             "jev-1.13.0"
           )

    choose(view, %{source: "system_one", profile: "jev-extraction"})
    # Staging stores nothing.
    refute Settings.value!(Decisions.setting())["enabled"]
    view |> element("#review-bar-review") |> render_click()
    assert has_element?(view, "[data-consequence='intelligence:categories']", "paid call")
    save_review(view)

    assert Settings.value!(Decisions.setting()) == %{
             "enabled" => true,
             "scope" => "all",
             "profile" => "jev-extraction",
             "key_ids" => [],
             "epoch" => "1"
           }

    assert has_element?(view, "#categories-message", "existing labels stay")
    assert Repo.aggregate(Judgment, :count) == 0

    choose(view, %{source: "labeling"})
    refute has_element?(view, "#categories-connection")
    save_review(view)
    refute Settings.value!(Decisions.setting())["enabled"]
    assert Settings.value!(Decisions.setting())["profile"] == "jev-extraction"
  end

  test "without an enabled connection, System One says where to set one up", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/intelligence?tab=categories")
    choose(view, %{source: "system_one"})

    assert has_element?(
             view,
             "#categories-no-connection a[href='/configure/routing?tab=judges#system-one-setup']"
           )

    refute has_element?(view, "#review-bar-save")
  end

  test "limiting to keys needs a key and saves only those keys", %{conn: conn} do
    connection!()
    {:ok, key, _} = Keys.create_key(%{name: "categories-client"})
    {:ok, internal, _} = Keys.create_key(%{name: "categories-internal", role: "classification"})
    {:ok, revoked, _} = Keys.create_key(%{name: "categories-revoked"})
    {:ok, _} = Keys.revoke_key(revoked.name)
    {:ok, view, _} = live(conn, ~p"/configure/intelligence?tab=categories")

    choose(view, %{source: "system_one"})
    choose(view, %{source: "system_one", profile: "jev-extraction"})
    assert has_element?(view, "#categories-limit:not([open])")
    assert has_element?(view, "#categories-keys option[value='#{key.id}']")
    refute has_element?(view, "#categories-keys option[value='#{internal.id}']")
    refute has_element?(view, "#categories-keys option[value='#{revoked.id}']")

    choose(view, %{source: "system_one", profile: "jev-extraction", limit: "true", key_ids: [""]})
    assert has_element?(view, "#categories-error", "at least one client key")
    refute has_element?(view, "#review-bar-save")

    choose(view, %{
      source: "system_one",
      profile: "jev-extraction",
      limit: "true",
      key_ids: ["", key.id]
    })

    refute has_element?(view, "#categories-error")
    save_review(view)
    policy = Settings.value!(Decisions.setting())
    assert policy["scope"] == "keys" and policy["key_ids"] == [key.id]
  end

  test "a stored policy from before scope reads as limited to its keys", %{conn: conn} do
    connection!()
    {:ok, key, _} = Keys.create_key(%{name: "categories-legacy"})
    {:ok, _} = Settings.put(Decisions.setting(), %{"enabled" => false})

    Repo.update_all(
      from(s in Ixway.Operator.Setting, where: s.key == ^Decisions.setting()),
      set: [
        value: %{
          "value" => %{
            "enabled" => true,
            "profile" => "jev-extraction",
            "key_ids" => [key.id],
            "epoch" => "live-1"
          }
        }
      ]
    )

    SettingsCache.refresh(Decisions.setting())
    {:ok, view, _} = live(conn, ~p"/configure/intelligence?tab=categories")

    assert has_element?(view, "#categories-source input[value=system_one][checked]")
    assert has_element?(view, "#categories-limit[open] input[name='categories[limit]'][checked]")
    assert has_element?(view, "#categories-keys option[value='#{key.id}'][selected]")
  end

  test "starting a new classification round goes through the review bar", %{conn: conn} do
    connection!()

    {:ok, _} =
      Settings.put(Decisions.setting(), %{
        "enabled" => true,
        "scope" => "all",
        "profile" => "jev-extraction",
        "epoch" => "1"
      })

    {:ok, view, _} = live(conn, ~p"/configure/intelligence?tab=categories")
    assert has_element?(view, "#categories-retry", "Start a new classification round")
    view |> element("#categories-retry") |> render_click()
    assert Settings.value!(Decisions.setting())["epoch"] == "1"
    assert has_element?(view, "#categories-retry[disabled]")
    view |> element("#review-bar-review") |> render_click()

    assert has_element?(
             view,
             "[data-consequence='intelligence:categories']",
             "classify again instead of reusing earlier answers"
           )

    assert has_element?(
             view,
             "[data-consequence='intelligence:categories']",
             "one paid System One call when it is next labeled"
           )

    save_review(view)
    assert Settings.value!(Decisions.setting())["epoch"] == "2"
    assert Repo.aggregate(Judgment, :count) == 0
  end

  test "a viewer without intelligence authority cannot commit or stage categories", %{
    conn: conn,
    user: user
  } do
    connection!()
    {:ok, view, _} = live(conn, ~p"/configure/intelligence?tab=categories")
    before = Settings.value!(Decisions.setting())

    analyst = AccountsFixtures.user_fixture(%{role: "analyst"})

    change = %{
      key: CategoriesChange.key(),
      object: CategoriesChange,
      payload: %{
        "policy" => %{
          "enabled" => true,
          "scope" => "all",
          "profile" => "jev-extraction",
          "key_ids" => [],
          "epoch" => "1"
        }
      },
      revision: Settings.revision(Decisions.setting()),
      order: 0
    }

    assert {:error, _} = CategoriesChange.commit(Scope.for_user(analyst), change)
    assert Settings.value!(Decisions.setting()) == before

    # Staged while permitted, then the role is withdrawn: neither a further
    # edit nor the review bar's Save may write it.
    choose(view, %{source: "system_one"})
    choose(view, %{source: "system_one", profile: "jev-extraction"})
    assert has_element?(view, "#review-bar-save")
    Repo.update!(Ecto.Changeset.change(user, role: "analyst"))
    Process.flag(:trap_exit, true)

    for forged <- [
          fn -> choose(view, %{source: "labeling"}) end,
          fn -> render_hook(view, "save_draft", %{}) end
        ] do
      try do
        forged.()
      catch
        :exit, _reason -> :left
      end
    end

    assert Settings.value!(Decisions.setting()) == before
  end

  test "recent classifications open their cost on row click and list actions in a menu", %{
    conn: conn
  } do
    ledger = Ecto.UUID.generate()
    source = Ecto.UUID.generate()

    row =
      Repo.insert!(%Judgment{
        claim_key: Ecto.UUID.generate(),
        request_id: source,
        session_id: "client-session",
        generation: "g",
        profile_revision: "p",
        question_revision: "q",
        ask_hash: "a",
        provider: "typesafe",
        source_requested_at: DateTime.utc_now(),
        project_id: Project.default_id(),
        source: "extraction",
        intent: "extraction",
        purpose: "extraction_turn",
        profile: "jev-extraction",
        requested_model: "jev-1.13.0",
        verdict: "ready",
        answers: %{"activity" => %{"choice" => "analyze"}, "domain" => %{"choice" => "data"}},
        usage: %{"input_tokens" => 100, "output_tokens" => 2},
        latency_ms: 42,
        judge_request_id: ledger
      })

    {:ok, view, _} = live(conn, ~p"/configure/intelligence?tab=categories")

    assert has_element?(
             view,
             "#categories-evidence:not([open]) summary",
             "Recent classifications"
           )

    tr = ".masu-row:has(#categories-row-#{row.id})"
    assert has_element?(view, "#{tr} a[data-row-link][href^='/requests/#{ledger}']", "jev-1.13.0")
    assert has_element?(view, "#{tr} [role=gridcell]", "Turn")
    assert has_element?(view, "#{tr} [role=gridcell]", "Classified")
    assert has_element?(view, "#{tr} [role=gridcell]", "activity analyze · domain data")
    refute has_element?(view, "#{tr} [role=gridcell]", "extraction_turn")

    assert has_element?(
             view,
             "#{tr} .ix-row-menu [role=menu] a[href^='/requests/#{ledger}']",
             "Inspect cost"
           )

    assert has_element?(
             view,
             "#{tr} .ix-row-menu [role=menu] a[href^='/requests/#{source}']",
             "Open labeled request"
           )

    # The row itself opens the cost, as its marked link does.
    grid = IxwayWeb.GridHelpers.grid_id(view, "categories-rows")
    assert {:navigate, "/requests/" <> _} = Masu.Test.activate_row(view, grid, row.id)
  end
end
