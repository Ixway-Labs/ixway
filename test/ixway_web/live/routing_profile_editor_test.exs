defmodule IxwayWeb.RoutingProfileEditorTest do
  @moduledoc """
  Gateway › Routing › Profiles (ADR-0249 decisions 2 to 4): the strip of
  what a profile did, strategy cards with readiness, generated option forms,
  quality-class bands, and the one save convention.
  """

  use IxwayWeb.ConnCase, async: false

  import IxwayWeb.RoutingProfileFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Gateway.{Key, Registry}
  alias Ixway.Gateway.Routing.{Catalog, Classifier}
  alias Ixway.Intelligence.Assignments
  alias Ixway.Operator.{Connections, GatewayConfig, GatewayEditor, Settings, SettingsCache}
  alias Ixway.Repo
  alias Ixway.Routing.Intelligence.Config, as: JudgeConfig
  alias Ixway.RoutingDecisionFixtures, as: Decisions
  alias IxwayWeb.ConfigureReview

  setup [:register_and_log_in_user, :local_topology]

  @fast %{"backend" => "edit-local", "model" => "fast"}
  @smart %{"backend" => "edit-local", "model" => "smart"}

  test "delete is reviewed, can be discarded, and removes the profile only on Save", %{conn: conn} do
    name = save_profile(%{})
    {:ok, view, _} = live(conn, "/configure/routing")
    html = view |> element("[id$='-delete']", "Delete") |> render_click()
    assert html =~ "Delete routing profile ixway/edit"
    assert html =~ "Recorded decisions and usage history are kept"
    assert stored(name)
    render_click(view, "discard_draft")
    assert stored(name)
    view |> element("[id$='-delete']", "Delete") |> render_click()
    ConfigureReview.save_review(view)
    refute stored(name)
    refute has_element?(view, "#routing-profiles a", name)
  end

  test "a profile changed after deletion review is kept", %{conn: conn} do
    name = save_profile(%{})
    {:ok, view, _} = live(conn, "/configure/routing")
    view |> element("[id$='-delete']", "Delete") |> render_click()
    saved = stored(name)

    assert {:ok, _} =
             Connections.put_profile(
               %{
                 "original" => name,
                 "profile" => Map.put(saved, "mode", "enforce"),
                 "expected" => GatewayEditor.profile_revision(saved)
               },
               nil
             )

    ConfigureReview.save_review(view)
    assert stored(name)["mode"] == "enforce"
    assert has_element?(view, "#review-bar-save")
  end

  test "fallback choices stage, explain their consequence and survive Save and reopening", %{
    conn: conn
  } do
    name = save_profile(%{})
    {:ok, view, _} = open(conn, name)
    assert has_element?(view, "#routing-profile-fallbacks", "Fallback Models")
    assert has_element?(view, "#profile_fallback_safety")
    refute stored(name)["fallbacks"] && stored(name)["fallbacks"]["safety"]

    view
    |> form("#routing-profile-form",
      profile: %{fallbacks: %{safety: Jason.encode!(["edit-local", "smart"]), capacity: ""}}
    )
    |> render_change()

    assert has_element?(view, "#review-bar-count", "1 unsaved change")
    assert has_element?(view, "#routing-profile-models", "fallback only")
    view |> element("#review-bar-review") |> render_click()
    assert has_element?(view, "#review-dialog", "Safety refusal fallback")
    assert has_element?(view, "#review-dialog", "another provider")
    ConfigureReview.save_review(view)
    assert stored(name)["fallbacks"] == %{"safety" => @smart}
    assert {:ok, intent} = Registry.intent(name)
    assert intent.fallbacks == %{safety: %{backend: "edit-local", model: "smart"}}

    {:ok, reopened, _} = open(conn, name)

    assert has_element?(
             reopened,
             ~s(#profile_fallback_safety option[selected][value='["edit-local","smart"]'])
           )

    refute has_element?(reopened, "#review-bar")

    reopened
    |> form("#routing-profile-form", profile: %{fallbacks: %{safety: "", capacity: ""}})
    |> render_change()

    ConfigureReview.save_review(reopened)
    assert (stored(name)["fallbacks"] || %{}) == %{}
  end

  test "the list shows each profile and flags an Enforced one that decides nothing", %{
    conn: conn
  } do
    name =
      save_profile(%{
        "mode" => "enforce",
        "strategy" => %{"module" => "Ixway.Gateway.Routing.Stage", "opts" => %{}}
      })

    key = Decisions.key()

    for _ <- 1..12 do
      Decisions.seed(key, %{
        "intent" => name,
        "reason" => "strategy",
        "strategy" => Decisions.strategy("Ixway.Gateway.Routing.SystemOne", "enforce", "none")
      })
    end

    {:ok, view, _} = live(conn, ~p"/configure/routing")

    assert %{"strategy" => "Stage" <> _} = profile_row(view, "ixway/edit")
    assert has_element?(view, "#routing-profile-ixway-edit-week [data-flag=declining]", "0 of 12")

    view |> element("#routing-profile-ixway-edit-edit") |> render_click()
    assert_patch(view, "/configure/routing?profile=ixway%2Fedit")
    assert has_element?(view, "#routing-pipeline-flag", "decided 0 of 12")
    assert has_element?(view, "#routing-pipeline-strategy.is-warn", "fell back 12")

    # Setup flags it by the same rule, and opens this profile's editor.
    {:ok, setup, _} = live(conn, ~p"/configure/setup")

    assert has_element?(
             setup,
             ~s(a[href="/configure/routing?profile=ixway%2Fedit"]),
             "Open profile"
           )
  end

  test "private Intelligence connections can back a chat judge without becoming client targets",
       %{conn: conn} do
    sources = Ixway.Intelligence.Connections

    entry = %{
      "kind" => "network",
      "base_url" => "http://lab:8888",
      "model" => "judge",
      "dialect" => "openai_chat"
    }

    on_exit(fn -> SettingsCache.delete(sources.setting()) end)
    assert {:ok, _} = Settings.put(sources.setting(), %{"lab" => entry})
    name = save_profile(%{})
    {:ok, view, _} = open(conn, name)
    choose(view, Classifier)
    selector = sources.selector("lab")
    assert has_element?(view, "#profile_opts_model option[value='#{selector}']", "lab · judge")
    refute has_element?(view, "#routing-profile-models option[value='#{selector}']")

    choose(view, Classifier, %{
      model: selector,
      prompt_file: Classifier.Document.shipped(:prompt),
      card_file: Classifier.Document.shipped(:card),
      call: "deferred"
    })

    view |> element("#review-bar-review") |> render_click()
    assert has_element?(view, "#review-dialog", "dedicated routing role key")
    ConfigureReview.save_review(view)
    assert get_in(stored(name), ["strategy", "opts", "model"]) == selector
    assert Repo.get_by(Key, role: "routing")
    assert Assignments.references()["lab"] == ["Routing · " <> name]
  end

  test "every shipped strategy is a card with a readiness word, three labelled experimental", %{
    conn: conn
  } do
    # Starting from Pool, every strategy in catalogue order is a change.
    name =
      save_profile(%{"strategy" => %{"module" => "Ixway.Gateway.Routing.Pool", "opts" => %{}}})

    {:ok, view, _} = open(conn, name)

    for module <- Catalog.strategies() do
      id = "#strategy-" <> dom_slug(IxwayWeb.RoutingStrategies.label(module))
      assert has_element?(view, id <> "[data-status]")

      # Waiting only on its own required options is configuration, not
      # setup: the card shows no word for it.
      if has_element?(view, id <> "[data-status=needs_options]"),
        do: refute(has_element?(view, id <> "-status")),
        else: assert(has_element?(view, id <> "-status[data-status]"))

      assert has_element?(view, id <> "-experimental") == Catalog.experimental?(module)
    end

    assert has_element?(view, "#strategy-declared-order-status", "Available")
    assert has_element?(view, "#strategy-system-one[data-status=needs_options]")
    refute render(view) =~ "Needs options"
  end

  test "strategy cards read in display order, each linking to its guide section", %{conn: conn} do
    name =
      save_profile(%{"strategy" => %{"module" => "Ixway.Gateway.Routing.Pool", "opts" => %{}}})

    {:ok, view, _} = open(conn, name)

    ids =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#routing-strategies .ix-option")
      |> LazyHTML.attribute("id")

    assert ids == [
             "strategy-stage",
             "strategy-system-one",
             "strategy-task-intent",
             "strategy-classifier",
             "strategy-capability",
             "strategy-economic",
             "strategy-live",
             "strategy-pool",
             "strategy-escalation",
             "strategy-external-router",
             "strategy-cache-shadow",
             "strategy-declared-order"
           ]

    for module <- Catalog.strategies() do
      id = "#strategy-" <> dom_slug(IxwayWeb.RoutingStrategies.label(module)) <> "-guide"
      href = "/docs/" <> Catalog.doc(module)
      assert has_element?(view, ~s(#{id}[href="#{href}"]), "Guide"), inspect(module)
    end

    assert has_element?(view, "#strategy-pool input[checked]")
  end

  test "a cold-start latency objective reads needs setup before saving", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/routing?profile=new")
    assert has_element?(view, "dialog#routing-profile-create h2", "Add routing profile")

    view
    |> form("#routing-profile-form",
      profile: %{
        name_suffix: "cold",
        targets_present: "1",
        targets: [Jason.encode!(["edit-local", "fast"])]
      }
    )
    |> render_change()

    choose(view, Ixway.Gateway.Routing.Live, %{objective: "latency"})

    assert has_element?(view, "#strategy-live-status", "Needs setup")
    assert has_element?(view, "#routing-strategy-readiness-status", "Needs setup")
    # What it needs is set apart from ordinary notes.
    assert has_element?(
             view,
             "#routing-strategy-readiness .ix-readiness-needs[data-reason=no_latency_samples]"
           )

    assert has_element?(view, "#routing-strategy-readiness [data-reason=no_latency_samples]")

    assert has_element?(
             view,
             ~s(#routing-strategy-readiness a[href="/docs/routing-profiles#live"]),
             "Why"
           )

    assert :error = Registry.intent("ixway/cold")
  end

  test "a strategy card that needs setup says what and links to where it is set up", %{
    conn: conn
  } do
    name = save_profile(%{})
    {:ok, view, _} = open(conn, name)

    # Neither model declares performance, which Economic needs.
    card =
      "#strategy-" <> dom_slug(IxwayWeb.RoutingStrategies.label(Ixway.Gateway.Routing.Economic))

    assert has_element?(view, card <> "-status", "Needs setup")

    assert has_element?(
             view,
             card <>
               ~s(-needs[data-reason=no_declared_performance] a[href="/configure/providers"]),
             "Set up in Model specs"
           )
  end

  test "creating a profile reviews a draft and cancel discards only the new profile", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/configure/routing?profile=new")
    assert has_element?(view, "dialog#routing-profile-create")
    fields = %{name_prefix: "ixway/", name_suffix: "draft", targets: [encode(@fast)]}
    view |> form("#routing-profile-form", profile: fields) |> render_change()
    view |> form("#routing-profile-form", profile: fields) |> render_submit(%{"review" => "true"})

    assert has_element?(view, "dialog#review-dialog")
    refute has_element?(view, "dialog#routing-profile-create")
    refute stored("ixway/draft")
    view |> element("#review-dialog-cancel") |> render_click()
    assert has_element?(view, "#routing-profile-create #profile_name[value=draft]")
    view |> element("#routing-profile-create-cancel") |> render_click()
    refute has_element?(view, "dialog#routing-profile-create")
    refute has_element?(view, "#review-bar")
  end

  test "a new profile's name is a fixed prefix and the rest", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/routing?profile=new")
    assert has_element?(view, ~s(#profile_name_prefix option[value="ixway/"][selected]))

    # A prefix typed into the rest is not doubled.
    view
    |> form("#routing-profile-form",
      profile: %{name_prefix: "claude-ixway-", name_suffix: "ixway/team"}
    )
    |> render_change()

    assert has_element?(view, ~s(#profile_name_prefix option[value="claude-ixway-"][selected]))
    assert has_element?(view, ~s(#profile_name[value="team"]))
    assert has_element?(view, "#review-bar")
    refute has_element?(view, "#review-bar-problem", "intent name must start")
  end

  test "two models whose names slug alike keep ids of their own, in the list and the flow",
       %{conn: conn} do
    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "alike",
                 "models" => "gpt-4.1,gpt-4-1",
                 "engine" => "local",
                 "dialect" => "openai_chat",
                 "base_url" => "http://localhost:1",
                 "auth" => "none"
               },
               nil
             )

    {:ok, view, _} = live(conn, ~p"/configure/routing?profile=new")

    view
    |> form("#routing-profile-form",
      profile: %{
        name_suffix: "alike",
        targets_present: "1",
        targets: [Jason.encode!(["alike", "gpt-4.1"]), Jason.encode!(["alike", "gpt-4-1"])]
      }
    )
    |> render_change()

    ids = fn selector ->
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> LazyHTML.attribute("id")
    end

    listed = ids.(~s([id^="routing-target-alike-gpt-4-1"]))
    assert length(listed) == 2 and length(Enum.uniq(listed)) == 2

    view |> element("#routing-profile-view-flow") |> render_click()
    drawn = ids.(~s([id^="routing-flow-model-alike-gpt-4-1"]))
    assert length(drawn) == 2 and length(Enum.uniq(drawn)) == 2

    # A name no other row shares keeps its plain slug.
    assert IxwayWeb.DashboardComponents.dom_slugs(["edit-local / fast", "gpt-4.1", "gpt-4-1"])[
             "edit-local / fast"
           ] == "edit-local-fast"
  end

  test "a new profile's dialog says why Review is unavailable, beside it", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/routing?profile=new")
    refute has_element?(view, "#routing-profile-create-problem")

    # Named, but no models yet: Save would be refused. The page's bar sits
    # under the dialog's backdrop, so the dialog says why itself.
    view
    |> form("#routing-profile-form", profile: %{name_prefix: "ixway/", name_suffix: "team"})
    |> render_change()

    assert has_element?(view, "#review-bar-problem")

    assert has_element?(
             view,
             "dialog#routing-profile-create #routing-profile-create-problem",
             "Save would be refused"
           )

    assert has_element?(
             view,
             ~s(#routing-profile-create button[name=review][disabled][aria-describedby="routing-profile-create-problem"])
           )
  end

  test "System One's judge purpose explains the chosen choice", %{conn: conn} do
    name = save_profile(%{})
    {:ok, view, _} = open(conn, name)
    choose(view, Ixway.Gateway.Routing.SystemOne)

    assert has_element?(view, "[data-option=purpose] .label", "Scoring basis")
    assert has_element?(view, "#profile_opts_purpose-help", "weak answer")

    choose(view, Ixway.Gateway.Routing.SystemOne, %{purpose: "task"})
    assert has_element?(view, "#profile_opts_purpose-help", "capability card")
  end

  test "the requested-tier choice says what the chosen rule does", %{conn: conn} do
    name = save_profile(%{})
    {:ok, view, _} = open(conn, name)
    assert render(view) =~ "a minimum: no model below it is used"

    view
    |> form("#routing-profile-form", profile: %{requested_tier: "hint"})
    |> render_change()

    assert render(view) =~ "recorded but not applied"
  end

  test "Discard shows the saved profile again", %{conn: conn} do
    name = save_profile(%{})
    {:ok, view, _} = open(conn, name)
    choose(view, Ixway.Gateway.Routing.SystemOne)
    assert has_element?(view, "[data-option=purpose]")

    view |> element("#review-bar-discard") |> render_click()

    refute has_element?(view, "#review-bar")
    refute has_element?(view, "[data-option=purpose]")
    assert has_element?(view, "#strategy-declared-order input[checked]")
  end

  test "the pin note says when a pinned strategy can never move a session", %{conn: conn} do
    {:ok, judge} = JudgeConfig.profile(%{"provider" => "typesafe"})
    assert {:ok, _} = Settings.put(JudgeConfig.setting(), %{"judge" => judge})
    name = save_profile(%{})
    {:ok, view, _} = open(conn, name)

    choose(view, Ixway.Gateway.Routing.SystemOne, %{profile: "judge"})

    assert has_element?(
             view,
             "#routing-strategy-readiness [data-reason=pinned_first_request_falls_back]",
             "never moves a session"
           )

    refute has_element?(view, "#routing-strategy-readiness [data-reason=pinned]")

    choose(view, Ixway.Gateway.Routing.Stage)
    assert has_element?(view, "#routing-strategy-readiness [data-reason=pinned]")
  end

  # Staging fires on every form change. As a checked command it took the
  # organization-wide authority lock and wrote an audit row each time, so one
  # long lock holder froze the editor; the save stays checked and audited.
  test "choosing a strategy stages outside the checked-command path", %{conn: conn} do
    name = save_profile(%{})
    {:ok, view, _} = open(conn, name)
    before = Repo.aggregate(Ixway.Accounts.AccessAudit, :count)

    choose(view, Ixway.Gateway.Routing.Live, %{objective: "latency"})

    assert has_element?(view, "#review-bar-count", "1 unsaved change")
    assert Repo.aggregate(Ixway.Accounts.AccessAudit, :count) == before
  end

  test "enforcing a strategy that needs setup says so in the review", %{conn: conn} do
    name = save_profile(%{})
    {:ok, view, _} = open(conn, name)

    choose(view, Ixway.Gateway.Routing.Live, %{objective: "latency"})
    view |> form("#routing-profile-form", profile: %{mode: "enforce"}) |> render_change()

    view |> element("#review-bar-review") |> render_click()
    assert has_element?(view, "#review-dialog", "Live needs setup:")
    refute has_element?(view, "#review-dialog", "cannot decide yet")
  end

  test "an edit stages one change, Save writes it, and an unchanged draft unstages", %{
    conn: conn
  } do
    name = save_profile(%{})
    {:ok, view, _} = open(conn, name)
    refute has_element?(view, "#review-bar")

    choose(view, Ixway.Gateway.Routing.Stage, %{confidence_threshold: "0.7"})
    assert has_element?(view, "#review-bar-count", "1 unsaved change")
    assert stored(name)["strategy"]["module"] == "Ixway.Gateway.Routing.Declared"

    view |> element("#review-bar-review") |> render_click()
    assert has_element?(view, "#review-dialog", "Routing profile ixway/edit")
    assert has_element?(view, "#review-dialog", "Strategy Stage")

    ConfigureReview.save_review(view)
    assert %{"module" => "Ixway.Gateway.Routing.Stage", "opts" => opts} = stored(name)["strategy"]
    assert opts["confidence_threshold"] == 0.7
    assert opts["capable"] == "frontier"
    refute has_element?(view, "#review-bar")

    choose(view, Ixway.Gateway.Routing.Stage, %{confidence_threshold: "0.5"})
    assert has_element?(view, "#review-bar")
    choose(view, Ixway.Gateway.Routing.Stage, %{confidence_threshold: "0.7"})
    refute has_element?(view, "#review-bar")
  end

  test "every shipped strategy can be configured and saved without JSON", %{conn: conn} do
    {:ok, judge} = JudgeConfig.profile(%{"provider" => "typesafe"})
    assert {:ok, _} = Settings.put(JudgeConfig.setting(), %{"judge" => judge})
    prompt = Classifier.Document.shipped(:prompt)
    card = Classifier.Document.shipped(:card)

    samples = %{
      Ixway.Gateway.Routing.Capability => %{task_class: "code_edit"},
      Ixway.Gateway.Routing.External => %{route_id: "auto"},
      Ixway.Gateway.Routing.Classifier => %{
        model: "smart",
        prompt_file: prompt,
        card_file: card,
        call: "off"
      },
      Ixway.Gateway.Routing.Escalation => %{model: "smart", prompt_file: prompt},
      Ixway.Gateway.Routing.SystemOne => %{profile: "judge"}
    }

    # Starting from Pool, every strategy in catalogue order is a change.
    name =
      save_profile(%{"strategy" => %{"module" => "Ixway.Gateway.Routing.Pool", "opts" => %{}}})

    {:ok, view, _} = open(conn, name)

    for module <- Catalog.strategies() do
      choose(view, module, Map.get(samples, module, %{}))

      # Task intent's one required option is its lanes: added with a button
      # and filled from the lane's model picker, never typed as JSON.
      if module == Ixway.Gateway.Routing.TaskIntent do
        view |> element("#routing-task-lanes-add-subagent") |> render_click()
        lane_models(view, 0, [@fast])
      end

      refute has_element?(view, "#review-bar-problem"),
             inspect(module) <> ": " <> problem(view)

      ConfigureReview.save_review(view)

      assert stored(name)["strategy"]["module"] == inspect(module),
             "#{inspect(module)} was not saved"

      assert {:ok, intent} = Registry.intent(name)
      assert elem(intent.strategy, 0) == module
    end
  end

  test "Task intent's lanes are added, named, filled, reordered and removed, and Save writes them",
       %{conn: conn} do
    name = save_profile(%{})
    {:ok, view, _} = open(conn, name)
    choose(view, Ixway.Gateway.Routing.TaskIntent)

    refute has_element?(view, "#profile_opts_tasks")
    assert has_element?(view, "#routing-task-lanes-empty", "No tasks yet")

    # A task: a name, a definition and its models, each staged as typed.
    view |> element("#routing-task-lanes-add") |> render_click()
    assert has_element?(view, "#routing-task-lanes-0-name[value=task_1]")
    assert has_element?(view, "#routing-task-lanes-0-status", "Needs a fix")
    assert has_element?(view, "#routing-task-lanes-0-problem", "needs at least one target")

    view
    |> form("#routing-profile-form",
      profile: %{
        tasks: %{"0" => %{name: " UI ", definition: "  Building screens and components.  "}}
      }
    )
    |> render_change()

    lane_models(view, 0, [@smart, @fast])
    assert has_element?(view, "#routing-task-lanes-0-status", "Ready")
    refute has_element?(view, "#routing-task-lanes-0-problem")

    # Earlier and Later, and a drag inside the lane, reorder only the lane.
    view
    |> element(~s(#routing-task-lanes-0-target-edit-local-fast button[phx-value-direction="up"]))
    |> render_click()

    assert lane_order(view, 0) == ["fast", "smart"]

    move_models(view, "routing-task-lanes-0-models", encode(@smart),
      parent: "0",
      before: encode(@fast)
    )

    assert lane_order(view, 0) == ["smart", "fast"]

    # Narabe's neighbour-based move stages the same draft and cannot copy
    # an item from another list or invent a model.
    move = %{"v" => 1, "ids" => [encode(@fast)], "parent" => "0", "before" => encode(@smart)}
    render_hook(view, "profile_task", move)
    assert lane_order(view, 0) == ["fast", "smart"]
    refute stored(name)["strategy"]["opts"]["tasks"]
    render_hook(view, "profile_task", Map.put(move, "from", "another-list"))
    assert lane_order(view, 0) == ["fast", "smart"]
    render_hook(view, "profile_task", %{move | "ids" => ["forged-model"]})
    assert lane_order(view, 0) == ["fast", "smart"]

    render_hook(view, "profile_task", %{
      move
      | "ids" => [encode(@smart)],
        "before" => encode(@fast)
    })

    assert lane_order(view, 0) == ["smart", "fast"]

    # An unknown neighbour cannot replace the lane's current order.
    move_models(view, "routing-task-lanes-0-models", encode(@smart),
      parent: "0",
      before: "missing-neighbour"
    )

    assert lane_order(view, 0) == ["smart", "fast"]

    # The sub-agent lane is distinct and asks for no definition.
    view |> element("#routing-task-lanes-add-subagent") |> render_click()
    assert has_element?(view, "#routing-task-lanes-1", "Sub-agent requests")
    refute has_element?(view, "#routing-task-lanes-1-definition")
    refute has_element?(view, "#routing-task-lanes-add-subagent")
    lane_models(view, 1, [@fast])

    # A name typed naturally is made the one a client sends, and shown so.
    assert has_element?(view, "#routing-task-lanes-0-sent", "x-ixway-task: ui")

    # A reserved name is refused where it was typed, and the task keeps its
    # name; typing a usable one clears the refusal.
    view
    |> form("#routing-profile-form", profile: %{tasks: %{"0" => %{name: "Other"}}})
    |> render_change()

    assert has_element?(view, "#routing-task-lanes-0-sent", "other is reserved")
    assert has_element?(view, "#routing-task-lanes-0-name[aria-invalid=true]")
    refute has_element?(view, "#review-bar-problem"), problem(view)

    view
    |> form("#routing-profile-form", profile: %{tasks: %{"0" => %{name: "UI"}}})
    |> render_change()

    assert has_element?(view, "#routing-task-lanes-0-sent", "x-ixway-task: ui")
    refute has_element?(view, "#routing-task-lanes-0-name[aria-invalid]")
    refute has_element?(view, "#review-bar-problem"), problem(view)
    ConfigureReview.save_review(view)

    assert %{"module" => "Ixway.Gateway.Routing.TaskIntent", "opts" => %{"tasks" => tasks}} =
             stored(name)["strategy"]

    assert tasks == [
             %{
               "name" => "ui",
               "definition" => "Building screens and components.",
               "targets" => [@smart, @fast]
             },
             %{"name" => "subagent", "targets" => [@fast]}
           ]

    assert {:ok, intent} = Registry.intent(name)
    assert {Ixway.Gateway.Routing.TaskIntent, opts} = intent.strategy
    assert Enum.map(opts[:tasks], & &1.name) == ["ui", "subagent"]

    # Removing a model and then its task stages again; the last task gone,
    # the profile reads as needing its tasks.
    view
    |> element(
      ~s(#routing-task-lanes-0-target-edit-local-fast button[phx-value-op="remove_target"])
    )
    |> render_click()

    assert lane_order(view, 0) == ["smart"]
    view |> element("#routing-task-lanes-1-remove") |> render_click()
    view |> element("#routing-task-lanes-0-remove") |> render_click()
    assert has_element?(view, "#routing-task-lanes-empty")
    assert has_element?(view, "#review-bar-problem")
  end

  test "a lane model the profile no longer has is named, kept until removed, and refused at Save",
       %{conn: conn} do
    name =
      save_profile(%{
        "strategy" => %{
          "module" => "Ixway.Gateway.Routing.TaskIntent",
          "opts" => %{"tasks" => [%{"name" => "ui", "targets" => [@smart, @fast]}]}
        }
      })

    {:ok, view, _} = open(conn, name)
    assert lane_order(view, 0) == ["smart", "fast"]

    # The profile drops a model the lane names: the lane says so in words.
    view
    |> form("#routing-profile-form",
      profile: %{targets_present: "1", targets: [encode(@fast)]}
    )
    |> render_change()

    assert has_element?(
             view,
             "#routing-task-lanes-0-target-edit-local-smart",
             "not a profile model"
           )

    assert has_element?(view, "#routing-task-lanes-0-status", "Needs a fix")
    assert has_element?(view, "#review-bar-problem")

    # Re-choosing the lane's pool models keeps the stray one until removed.
    lane_models(view, 0, [@fast])
    assert lane_order(view, 0) == ["smart", "fast"]

    view
    |> element(
      ~s(#routing-task-lanes-0-target-edit-local-smart button[phx-value-op="remove_target"])
    )
    |> render_click()

    assert lane_order(view, 0) == ["fast"]
    refute has_element?(view, "#review-bar-problem"), problem(view)
  end

  test "the lane control renders from its assigns alone, and disabled offers no edit" do
    target = %{
      backend: "edit-local",
      model: "fast",
      class: :standard,
      local: true,
      enabled: true,
      price: :unpriced,
      cooling_ms: 0,
      latency: nil,
      fallback_for: []
    }

    html =
      render_component(&IxwayWeb.RoutingSetupComponents.task_lanes/1,
        tasks: [
          %{"name" => "ui", "definition" => "Screens.", "targets" => [@fast]},
          %{"name" => "subagent", "targets" => [@fast]}
        ],
        targets: [target],
        judged: true,
        disabled: true
      )

    doc = LazyHTML.from_fragment(html)
    query = &(doc |> LazyHTML.query(&1) |> Enum.count())

    assert query.("#routing-task-lanes-0-name[disabled]") == 1
    assert query.("#routing-task-lanes-0-definition[disabled]") == 1
    assert query.("#routing-task-lanes-add[disabled]") == 1
    assert query.("#routing-task-lanes-1-remove[disabled]") == 1

    assert [config] =
             doc
             |> LazyHTML.query("#routing-task-lanes-0-models")
             |> LazyHTML.attribute("data-config")

    assert Jason.decode!(config)["readonly"] == true
    assert query.("[draggable]") == 0
    # The sub-agent lane is the one with no definition, and both are ready.
    assert query.("#routing-task-lanes-1-definition") == 0
    assert html =~ "Sub-agent requests"
    assert query.("[data-status=ready]") == 2
  end

  test "a gateway-wide value that overrides a profile option is named beside it", %{conn: conn} do
    name =
      save_profile(%{"strategy" => %{"module" => "Ixway.Gateway.Routing.Stage", "opts" => %{}}})

    assert {:ok, _} = Settings.put("routing.stage.confidence_threshold", 0.3)

    {:ok, view, _} = open(conn, name)

    assert has_element?(
             view,
             "#profile_opts_confidence_threshold-override[data-override='routing.stage.confidence_threshold']",
             "0.3"
           )

    assert has_element?(
             view,
             "#profile_opts_confidence_threshold-override a[href*='tab=advanced'][href$='#setting-routing-stage-confidence_threshold']",
             "Routing › Advanced"
           )

    refute has_element?(view, "#profile_opts_picker-override")
  end

  test "models sit in their class's band, with the minimum-quality line, and reorder there", %{
    conn: conn
  } do
    name = save_profile(%{"targets" => [@smart, @fast]})
    {:ok, view, _} = open(conn, name)

    assert has_element?(view, "#routing-band-frontier #routing-target-edit-local-smart")
    assert has_element?(view, "#routing-band-standard #routing-target-edit-local-fast")
    assert has_element?(view, "#routing-band-light.is-below", "below minimum")
    assert has_element?(view, "#routing-floor input[value=standard][checked]")

    # Light to Frontier, top to bottom, like the Minimum quality control; the
    # line sits above the minimum's band, with the unused bands over it.
    doc = view |> render() |> LazyHTML.from_fragment()

    assert doc |> LazyHTML.query(".ix-bands > *") |> LazyHTML.attribute("id") ==
             [
               "routing-band-light",
               "routing-floor",
               "routing-band-standard",
               "routing-band-frontier"
             ]

    values = &(doc |> LazyHTML.query("##{&1} input") |> LazyHTML.attribute("value"))
    assert values.("routing-floor") == ["light", "standard", "frontier"]

    choose(view, Ixway.Gateway.Routing.Stage)
    doc = view |> render() |> LazyHTML.from_fragment()
    values = &(doc |> LazyHTML.query("##{&1} input") |> LazyHTML.attribute("value"))
    assert values.("profile_opts_efficient") == ["light", "standard", "frontier"]
    assert has_element?(view, "#routing-target-edit-local-fast", "enabled")
    assert has_element?(view, "#routing-target-edit-local-fast", "unpriced")

    view
    |> element(~s(#routing-target-edit-local-fast button[phx-value-direction="up"]))
    |> render_click()

    ConfigureReview.save_review(view)
    assert stored(name)["targets"] == [@fast, @smart]

    # A drop names models of one band; one from another band is ignored.
    move_models(view, "routing-band-standard-models", [encode(@fast), encode(@smart)],
      parent: "standard",
      index: 0
    )

    refute has_element?(view, "#review-bar")
  end

  test "a draft survives a move to another tab and back", %{conn: conn} do
    name = save_profile(%{})
    {:ok, view, _} = open(conn, name)
    choose(view, Ixway.Gateway.Routing.Pool, %{objective: "remaining_quota"})

    view |> element("#settings-tab-judges") |> render_click()
    assert has_element?(view, "#settings-tab-profiles-staged", "1 unsaved")

    {:ok, view, _} =
      view
      |> element("#settings-tab-profiles")
      |> render_click()
      |> then(fn _ -> {:ok, view, nil} end)

    view |> render_patch("/configure/routing?" <> URI.encode_query(profile: name))
    assert has_element?(view, ~s(#strategy-pool input[checked]))
    assert has_element?(view, "#review-bar-count", "1 unsaved change")
  end

  test "a profile changed since it was staged is refused and the draft kept", %{conn: conn} do
    name = save_profile(%{})
    {:ok, view, _} = open(conn, name)
    choose(view, Ixway.Gateway.Routing.Stage)

    other = %{stored(name) | "mode" => "enforce"}

    assert {:ok, _} =
             Connections.put_profile(
               %{
                 "original" => name,
                 "profile" => other,
                 "expected" => GatewayEditor.profile_revision(stored(name))
               },
               nil
             )

    ConfigureReview.save_review(view)
    assert has_element?(view, "#review-dialog", "Not saved")
    assert stored(name)["strategy"]["module"] == "Ixway.Gateway.Routing.Declared"
    assert has_element?(view, "#review-bar")
  end

  test "a role without gateway configuration cannot stage or save a profile", %{
    conn: conn,
    user: user
  } do
    name = save_profile(%{})
    {:ok, view, _} = open(conn, name)
    before = GatewayConfig.editable()

    Repo.update!(Ecto.Changeset.change(user, role: "finance"))

    result =
      render_change(view, "profile_change", %{
        "profile" => %{"strategy" => "Ixway.Gateway.Routing.Stage"}
      })

    case result do
      html when is_binary(html) -> refute html =~ ~s(id="review-bar")
      {:error, {kind, _}} when kind in [:redirect, :live_redirect] -> :ok
    end

    assert GatewayConfig.editable() == before
  end

  test "a role holding gateway configuration stages; Save still re-checks it", %{
    conn: conn,
    user: user
  } do
    name = save_profile(%{})
    {:ok, view, _} = open(conn, name)
    choose(view, Ixway.Gateway.Routing.Stage)
    assert has_element?(view, "#review-bar")

    Repo.update!(Ecto.Changeset.change(user, role: "member"))
    ConfigureReview.save_review(view)

    assert stored(name)["strategy"]["module"] == "Ixway.Gateway.Routing.Declared"
  end

  defp problem(view) do
    if has_element?(view, "#review-bar-problem"),
      do: view |> element("#review-bar-problem") |> render(),
      else: ""
  end

  defp dom_slug(text), do: IxwayWeb.DashboardComponents.dom_slug(text)

  defp profile_row(view, name),
    do: IxwayWeb.GridHelpers.find_row(view, "routing-profiles", "name", name)
end
