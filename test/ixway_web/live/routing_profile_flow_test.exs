defmodule IxwayWeb.RoutingProfileFlowTest do
  @moduledoc "Editing profiles and inspecting decisions through the flow view."

  use IxwayWeb.ConnCase, async: false

  import IxwayWeb.RoutingProfileFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Repo
  alias Ixway.RoutingDecisionFixtures, as: Decisions
  alias IxwayWeb.ConfigureReview

  setup [:register_and_log_in_user, :local_topology]

  @fast %{"backend" => "edit-local", "model" => "fast"}
  @smart %{"backend" => "edit-local", "model" => "smart"}

  describe "the flow view (ADR-0288)" do
    test "the list is the default, and Flow is a patch of the address", %{conn: conn} do
      name = save_profile(%{})
      {:ok, view, _} = open(conn, name)

      refute has_element?(view, "#routing-flow")
      assert has_element?(view, "#routing-profile-view-list[aria-current]")
      refute has_element?(view, "#routing-profile-view-flow[aria-current]")
      assert has_element?(view, "#routing-profile-form")

      # A push, not a replace: Back returns to the other view.
      assert has_element?(view, "#routing-profile-view-flow[data-phx-link-state=push]")
      view |> element("#routing-profile-view-flow") |> render_click()
      assert_patch(view, "/configure/routing?" <> URI.encode_query(profile: name, view: "flow"))

      assert has_element?(view, "#routing-flow[role=application]")
      assert has_element?(view, "#routing-profile-view-flow[aria-current]")
      # The complete form and its deep links are available on demand.
      assert has_element?(
               view,
               "details#routing-flow-profile-settings:not([open]) #routing-profile-form"
             )

      assert has_element?(view, "#routing-strategies:not([open]) summary", "Compare strategies")

      view |> element("#routing-profile-view-list") |> render_click()
      assert_patch(view, "/configure/routing?" <> URI.encode_query(profile: name))
      refute has_element?(view, "#routing-flow")
    end

    test "the narrow flow names the mode and leads to the List to edit; ⇧L tidies nothing",
         %{conn: conn} do
      name = save_profile(%{"mode" => "enforce"})
      {:ok, view, _} = open_flow(conn, name)

      assert has_element?(view, "#routing-profile-flow-narrow-mode", "Enforced")

      view |> element("#routing-profile-flow-narrow-list", "Edit in List") |> render_click()
      assert_patch(view, "/configure/routing?" <> URI.encode_query(profile: name))
      refute has_element?(view, "#routing-flow")

      # The canvas keeps the places a person gave it: Hakushi's tidy up is
      # hidden, and its ⇧L held back (`guardTidy`, canvas_navigation.js).
      {:ok, view, _} = open_flow(conn, name)
      assert has_element?(view, "#routing-flow[data-no-tidy]")
    end

    test "?view=flow draws the route, arranged only by Hakushi, and labelled", %{conn: conn} do
      name = save_profile(%{})
      {:ok, view, _} = open_flow(conn, name)

      assert has_element?(view, ~s(#routing-flow[aria-label="Routing profile flow"]))

      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("#routing-flow-hook")
             |> LazyHTML.attribute("data-config")
             |> hd()
             |> JSON.decode!()
             |> Map.fetch!("wheel") == "pan"

      assert has_element?(view, "#routing-profile-flow-narrow", "Shadow: in declared order")
      assert has_element?(view, "#routing-profile-flow-narrow a[href='#routing-profile-models']")

      # Sized to the picture, so it opens at or near 100%.
      assert has_element?(view, ~s(#routing-flow-box[style*="--ix-flow-height"] #routing-flow))

      nodes = Hakushi.Test.nodes(view, "routing-flow")
      assert Enum.map(nodes, & &1.id) == ~w(start models decision end)
      # A node can be dragged to arrange the canvas; nothing else changes.
      refute Enum.any?(nodes, & &1.locked)
      assert has_element?(view, "#routing-flow-reset-layout[disabled]", "Reset layout")
      assert Enum.find(nodes, &(&1.id == "decision")).label == "Strategy"

      edges = for e <- Hakushi.Test.edges(view, "routing-flow"), do: {e.source, e.target}
      assert edges == [{"start", "models"}, {"models", "decision"}, {"decision", "end"}]

      # Handles only anchor the edges: down the trunk of Start, Models and
      # the decision, then left to right. The canvas is read-only, so
      # Hakushi hides them (and refuses a connect, below).
      handle = fn id, kind, side ->
        has_element?(
          view,
          ~s(#routing-flow .hakushi-node[data-id=#{id}] .hakushi-handle[data-kind=#{kind}][data-side=#{side}])
        )
      end

      assert handle.("start", "source", "bottom")
      assert handle.("models", "target", "top")
      assert handle.("models", "source", "bottom")
      assert handle.("decision", "target", "top")
      assert handle.("decision", "source", "right")
      assert handle.("end", "target", "left")
      refute has_element?(view, ~s(#routing-flow .hakushi-handle[data-kind=both]))

      assert has_element?(view, "#routing-flow .hakushi-node[data-id=start]", name)
      assert has_element?(view, "#routing-flow-models li", "fast")
      refute has_element?(view, "#routing-flow [data-hakushi-faint]")

      # No step is a setting: those sit in the bar above the canvas.
      for id <- ~w(who eligibility floor cooldowns pin dispatch),
          do: refute(has_element?(view, "#routing-flow .hakushi-node[data-id=#{id}]"), id)
    end

    test "an edit in the list redraws the flow, and the view survives it", %{conn: conn} do
      name = save_profile(%{"fallbacks" => %{"capacity" => @smart}})
      {:ok, view, _} = open_flow(conn, name)

      assert has_element?(view, "#routing-flow [data-hakushi-faint]", "Fallback")
      assert has_element?(view, "#routing-flow .hakushi-node[data-id=end]", "declared order")

      view |> form("#routing-profile-form", profile: %{mode: "enforce"}) |> render_change()

      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      assert has_element?(view, "#routing-profile-view-flow[aria-current]")
      assert has_element?(view, "#routing-flow .hakushi-node[data-id=end]", "decision's order")

      choose(view, Ixway.Gateway.Routing.TaskIntent)
      view |> element("#routing-task-lanes-add") |> render_click()
      lane_models(view, 0, [@fast])

      ids = view |> Hakushi.Test.nodes("routing-flow") |> Enum.map(& &1.id)
      assert ~w(decision lane-0 lane-otherwise add-task end) -- ids == []

      edges = for e <- Hakushi.Test.edges(view, "routing-flow"), do: {e.source, e.target}
      assert {"decision", "lane-0"} in edges
      assert {"lane-0", "end"} in edges
      assert has_element?(view, "#routing-flow .hakushi-node[data-id=decision]", "Classify task")

      # Discard puts the saved profile back in the picture too.
      view |> element("#review-bar-discard") |> render_click()
      ids = view |> Hakushi.Test.nodes("routing-flow") |> Enum.map(& &1.id)
      assert ids == ~w(start models decision end fallback)
    end

    test "a change sent from the browser other than a move is refused and changes nothing",
         %{conn: conn} do
      name = save_profile(%{})
      {:ok, view, _} = open_flow(conn, name)
      before = Hakushi.Test.nodes(view, "routing-flow")

      assert {:error, _reason} = Hakushi.Test.connect(view, "routing-flow", "start", "end")
      assert {:error, _reason} = Hakushi.Test.remove(view, "routing-flow", nodes: ["models"])

      assert {:error, _reason} =
               Hakushi.Test.move(view, "routing-flow", [{"decision", 900, 900, 500, 500}])

      assert Hakushi.Test.nodes(view, "routing-flow") == before

      refute {"start", "end"} in for(
               e <- Hakushi.Test.edges(view, "routing-flow"),
               do: {e.source, e.target}
             )

      refute has_element?(view, "#review-bar")
      assert stored(name)["mode"] == "shadow"
    end

    test "a node moved on the canvas keeps its place through edits, stages nothing, and is kept for the browser",
         %{conn: conn} do
      name = task_profile()
      {:ok, view, _} = open_flow(conn, name)
      place = fn id -> view |> Hakushi.Test.nodes("routing-flow") |> Enum.find(&(&1.id == id)) end

      assert :ok =
               Hakushi.Test.move(view, "routing-flow", [
                 {"lane-0", 1500, 40},
                 {"end", 1500, 600.5}
               ])

      assert_push_event(view, "routing-flow-layout", %{profile: ^name, nodes: nodes})
      assert nodes == %{"lane-0" => [1500, 40], "end" => [1500, 600.5]}
      assert {place.("lane-0").x, place.("lane-0").y} == {1500, 40}
      refute has_element?(view, "#review-bar")
      refute has_element?(view, "#routing-flow-reset-layout[disabled]")

      # Every edit re-draws the graph from the draft: the moved nodes stay,
      # a task added lands in its column, and nothing is staged by a move.
      view |> element("#routing-flow-lane-1-toggle") |> render_click()
      render_hook(view, "profile_task", %{"op" => "add", "name" => "docs"})
      assert has_element?(view, "#review-bar")
      assert {place.("lane-0").x, place.("lane-0").y} == {1500, 40}
      assert {place.("end").x, place.("end").y} == {1500, 600.5}
      assert place.("lane-2").x == 432

      # Removing the task above a moved branch keeps the place with the branch.
      assert :ok = Hakushi.Test.move(view, "routing-flow", "lane-1", {2000, 0})
      assert_push_event(view, "routing-flow-layout", %{nodes: %{"lane-1" => [2000, 0]}})
      render_hook(view, "profile_task", %{"op" => "remove", "task" => "0"})
      assert {place.("lane-0").x, place.("lane-0").y} == {2000, 0}
      assert_push_event(view, "routing-flow-layout", %{nodes: shifted})
      assert shifted == %{"lane-0" => [2000, 0], "end" => [1500, 600.5]}

      # Reset layout forgets them, for the page and the browser.
      view |> element("#routing-flow-reset-layout") |> render_click()
      assert_push_event(view, "routing-flow-layout", %{profile: ^name, nodes: empty})
      assert empty == %{}
      assert place.("lane-0").x == 432
      assert has_element?(view, "#routing-flow-reset-layout[disabled]")
      refute stored(name)["layout"]
    end

    test "the places the browser kept come back when the page mounts, checked", %{conn: conn} do
      name = task_profile()

      kept = %{
        name => %{"lane-1" => [1200, -80], "start" => ["x", 1], "../evil" => [0, 0]},
        "ixway/other" => %{"end" => [1, 1]},
        "new" => "not a map"
      }

      {:ok, view, _} =
        conn |> put_connect_params(%{"routing_flow_layout" => kept}) |> open_flow(name)

      nodes = Hakushi.Test.nodes(view, "routing-flow")
      lane = Enum.find(nodes, &(&1.id == "lane-1"))
      assert {lane.x, lane.y} == {1200, -80}
      assert Enum.find(nodes, &(&1.id == "start")).x == 0
      refute has_element?(view, "#routing-flow-reset-layout[disabled]")
    end

    test "settings sit beside the flow in the draft's words, each linked to its list control",
         %{conn: conn} do
      name = save_profile(%{})
      {:ok, view, _} = open_flow(conn, name)

      chip = fn id -> "#routing-flow-settings #routing-flow-setting-#{id}" end

      assert has_element?(view, chip.("pin"), "On")
      assert has_element?(view, chip.("tier"), "Minimum")
      assert has_element?(view, chip.("quality"), "Standard")
      # A default that says nothing has no chip.
      refute has_element?(view, chip.("location"))
      refute has_element?(view, chip.("cost"))

      # Each chip links to the list control that edits it, which is there.
      for {id, target} <- [
            {"pin", "profile_pin"},
            {"tier", "profile_requested_tier"},
            {"quality", "routing-floor"}
          ] do
        assert has_element?(view, ~s(#{chip.(id)}[href="##{target}"]))
        assert has_element?(view, "#routing-profile-form ##{target}")
        # The control sits in the closed All profile settings: the link opens it.
        assert has_element?(
                 view,
                 ~s(#{chip.(id)}[data-open-disclosure="routing-flow-profile-settings"])
               )

        assert has_element?(view, "details#routing-flow-profile-settings ##{target}")
      end

      for href <- ~w(#routing-profile-models #routing-strategies) do
        assert has_element?(
                 view,
                 ~s(#routing-profile-flow-narrow a[href="#{href}"][data-open-disclosure="routing-flow-profile-settings"])
               )
      end

      view
      |> form("#routing-profile-form",
        profile: %{pin: "false", location: "local_only", max_cost_per_mtok: "3"}
      )
      |> render_change()

      assert has_element?(view, chip.("pin"), "Off")
      assert has_element?(view, ~s(#{chip.("location")}[href="#profile_location"]), "Local only")
      assert has_element?(view, chip.("cost"), "$3.00 / 1M")
      assert has_element?(view, "#routing-profile-form #profile_location")
      assert has_element?(view, "#routing-profile-form #profile_max_cost_per_mtok")
    end

    test "the mode is chosen in the bar, and the strategy on the decision, as staged edits",
         %{conn: conn} do
      name = save_profile(%{})
      {:ok, view, _} = open_flow(conn, name)

      view |> form("#routing-flow-mode", profile: %{mode: "enforce"}) |> render_change()

      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      assert has_element?(view, "#routing-flow-mode-choice-1[checked]")
      # The list shows the same draft.
      assert has_element?(view, ~s(#profile_mode input[value=enforce][checked]))

      view
      |> form("#routing-flow-strategy",
        profile: %{strategy: inspect(Ixway.Gateway.Routing.TaskIntent)}
      )
      |> render_change()

      assert has_element?(view, "#routing-flow .hakushi-node[data-id=decision]", "Classify task")
      assert has_element?(view, "#routing-task-lanes-empty")
      assert has_element?(view, "#review-bar-count", "1 unsaved change")

      view |> form("#routing-flow-mode", profile: %{mode: "shadow"}) |> render_change()

      view
      |> form("#routing-flow-strategy",
        profile: %{strategy: inspect(Ixway.Gateway.Routing.Declared)}
      )
      |> render_change()

      # Back to what is saved: nothing staged.
      refute has_element?(view, "#review-bar")
    end

    test "a new profile is named on Start, as the list's own name fields", %{conn: conn} do
      {:ok, view, _} =
        live(conn, "/configure/routing?" <> URI.encode_query(profile: "new", view: "flow"))

      assert has_element?(
               view,
               ~s(#routing-flow-start-name-field[phx-hook=FlowField][data-event=profile_change][data-prefix="ixway/"])
             )

      # FlowField sends the fixed prefix and the rest typed.
      render_hook(view, "profile_change", %{
        "profile" => %{"name_prefix" => "ixway/", "name_suffix" => " coding "}
      })

      assert has_element?(view, "textarea#routing-flow-start-name", ~r/^\s*coding\s*$/)
      assert has_element?(view, "#profile_name[value=coding]")
      assert has_element?(view, "#review-bar-count", "1 unsaved change")

      # A saved profile's name is its identity: Start shows it, no field.
      {:ok, view, _} = open_flow(conn, save_profile(%{}))
      refute has_element?(view, "#routing-flow-start-name")
      assert has_element?(view, "#routing-flow .hakushi-node[data-id=start]", "ixway/edit")
    end

    test "Models reorders, adds and removes the profile's models, each staged", %{conn: conn} do
      name = save_profile(%{})
      {:ok, view, _} = open_flow(conn, name)

      models = fn ->
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#routing-flow-models li[title]")
        |> LazyHTML.attribute("title")
      end

      assert models.() == ["edit-local / fast", "edit-local / smart"]

      view
      |> element(~s(#routing-flow-model-edit-local-fast button[phx-value-direction=down]))
      |> render_click()

      assert models.() == ["edit-local / smart", "edit-local / fast"]
      assert has_element?(view, "#review-bar-count", "1 unsaved change")

      view
      |> element(~s(#routing-flow-model-edit-local-smart form))
      |> render_submit(%{
        "profile" => %{"targets_present" => "1", "targets" => [encode(@fast)]}
      })

      assert models.() == ["edit-local / fast"]
      assert has_element?(view, "#routing-profile-models #routing-target-edit-local-fast")
      refute has_element?(view, "#routing-profile-models #routing-target-edit-local-smart")

      view
      |> element("#routing-flow-models-add-1")
      |> render_change(%{
        "profile" => %{"targets_present" => "1", "targets" => [encode(@fast), encode(@smart)]}
      })

      # Back in the saved order: nothing is staged.
      assert models.() == ["edit-local / fast", "edit-local / smart"]
      refute has_element?(view, "#review-bar")
    end
  end

  describe "editing a Task intent profile on the flow (ADR-0288)" do
    defp task_profile do
      save_profile(%{
        "strategy" => %{
          "module" => "Ixway.Gateway.Routing.TaskIntent",
          "opts" => %{
            "tasks" => [
              %{"name" => "ui", "targets" => [@smart]},
              %{"name" => "review", "targets" => [@fast]}
            ]
          }
        }
      })
    end

    defp canvas_order(view, index) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#routing-flow-lane-#{index}-models [data-target]")
      |> LazyHTML.attribute("data-target")
      |> Enum.map(&(&1 |> Jason.decode!() |> List.last()))
    end

    # Each task branch's name: its field when it is open, else its name.
    defp canvas_names(view) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#routing-flow [data-lane=task]")
      |> Enum.map(fn branch ->
        case branch |> LazyHTML.query("input[id$=-name]") |> LazyHTML.attribute("value") do
          [name] -> name
          [] -> branch |> LazyHTML.query(".ix-flow-name") |> LazyHTML.text() |> String.trim()
        end
      end)
    end

    defp open_branch(view, index) do
      view |> element("#routing-flow-lane-#{index}-toggle") |> render_click()
    end

    test "every choice in a node is out of Hakushi's drag, so a press opens it", %{conn: conn} do
      {:ok, view, _} = open_flow(conn, task_profile())
      open_branch(view, 0)

      # Erabi draws a choice as a div[role=combobox], which Hakushi would
      # take as a press to drag the node (and its keys as the canvas's):
      # the choice never opened. Each picker sits under data-hakushi-nodrag.
      html = view |> render() |> LazyHTML.from_fragment()
      pickers = LazyHTML.query(html, "#routing-flow .ix-native-picker")
      shielded = LazyHTML.query(html, "#routing-flow [data-hakushi-nodrag] .ix-native-picker")

      assert Enum.count(pickers) >= 2
      assert Enum.count(shielded) == Enum.count(pickers)
      assert has_element?(view, "#routing-flow-strategy[data-hakushi-nodrag]")
      assert has_element?(view, "#routing-flow-lane-0-add[data-hakushi-nodrag]")
    end

    test "a branch's fields, models and controls carry hooks under their own ids",
         %{conn: conn} do
      {:ok, view, _} = open_flow(conn, task_profile())
      open_branch(view, 0)

      assert has_element?(view, "#routing-profile-flow-narrow dt", "Task ui")
      assert has_element?(view, "#routing-profile-flow-narrow dt", "Otherwise")
      assert has_element?(view, "#routing-profile-flow-narrow dd", "in declared order")

      lane = "#routing-flow-lane-0-models"
      assert has_element?(view, ~s(#{lane}[phx-hook=Narabe]))

      assert has_element?(
               view,
               ~s(#routing-flow-lane-0-drop[phx-hook=FlowDrop][data-task="0"][data-palette="true"][data-hakushi-nodrag])
             )

      assert has_element?(view, ~s(#{lane} [data-narabe-item] [data-target]))

      assert has_element?(
               view,
               ~s(#routing-flow-lane-0-name-field[phx-hook=FlowField][data-op=rename][data-task="0"][data-field=name])
             )

      assert has_element?(view, "#routing-flow-lane-0-name[value=ui]")

      assert has_element?(
               view,
               ~s(#routing-flow-lane-0-definition-field[phx-hook=FlowField][data-op=define])
             )

      assert has_element?(view, ~s(#routing-flow-add-task[phx-hook=FlowField][data-op=add]))

      # Models is the drag source: its primary models travel to a branch.
      assert has_element?(view, "#routing-flow-models[phx-hook=FlowPalette][data-hakushi-nodrag]")

      assert has_element?(
               view,
               ~s(#routing-flow-model-edit-local-fast[draggable=true][data-model])
             )

      # The list below keeps its own ids; no hook id is used twice.
      assert has_element?(view, "#routing-task-lanes-0-models[phx-hook=Narabe]")

      ids =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[phx-hook]")
        |> LazyHTML.attribute("id")

      assert length(ids) == length(Enum.uniq(ids))

      # Otherwise is declared order: no hook, nothing to drag or type.
      refute has_element?(view, "#routing-flow-lane-otherwise-models")
      refute has_element?(view, "#routing-flow .hakushi-node[data-id=lane-otherwise] input")
    end

    test "tasks are added by a natural name, named, defined and removed on the canvas",
         %{conn: conn} do
      name = task_profile()
      {:ok, view, _} = open_flow(conn, name)

      # The Add task field sends the name typed, as FlowField does on Enter.
      render_hook(view, "profile_task", %{"op" => "add", "name" => "UI work"})
      render_hook(view, "profile_task", %{"op" => "add", "name" => "architecture work"})

      assert canvas_names(view) == ["ui", "review", "ui_work", "architecture_work"]

      # The branch added last opens for editing; the others read as their
      # names and models.
      assert has_element?(view, "#routing-flow-lane-3-toggle[aria-expanded=true]", "Done")
      assert has_element?(view, "#routing-flow-lane-3-name[value=architecture_work]")
      assert has_element?(view, "#routing-flow-lane-2-toggle[aria-expanded=false]", "Edit")
      refute has_element?(view, "#routing-flow-lane-2-name")
      refute has_element?(view, "#routing-flow-lane-2-remove")
      assert has_element?(view, "#routing-task-lanes-2-name[value=ui_work]")
      assert has_element?(view, "#routing-task-lanes-3-name[value=architecture_work]")
      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      refute has_element?(view, "#routing-flow-add-task-refused")

      # A name that cannot be used adds nothing and says why, beside the field.
      render_hook(view, "profile_task", %{"op" => "add", "name" => "Other"})
      assert has_element?(view, "#routing-flow-add-task-refused", "other is reserved")
      assert has_element?(view, "#routing-flow-add-task-name[aria-invalid=true]")
      render_hook(view, "profile_task", %{"op" => "add", "name" => "UI-work"})

      assert has_element?(
               view,
               "#routing-flow-add-task-refused",
               "Another task is already named ui_work."
             )

      assert length(canvas_names(view)) == 4

      # The refusal stays until the next name typed there.
      render_hook(view, "profile_task", %{"op" => "add", "name" => "Docs"})
      refute has_element?(view, "#routing-flow-add-task-refused")
      refute has_element?(view, "#routing-flow-add-task-name[aria-invalid]")

      # Rename and define in place, committed as FlowField sends them.
      open_branch(view, 0)
      refute has_element?(view, "#routing-flow-lane-4-name")

      render_hook(view, "profile_task", %{
        "op" => "rename",
        "task" => "0",
        "name" => "Screens & UI"
      })

      render_hook(view, "profile_task", %{
        "op" => "define",
        "task" => "0",
        "definition" => " Screens. "
      })

      assert has_element?(view, "#routing-flow-lane-0-name[value=screens_ui]")
      assert has_element?(view, "textarea#routing-flow-lane-0-definition", ~r/^\s*Screens\.\s*$/)
      assert has_element?(view, "#routing-task-lanes-0-name[value=screens_ui]")
      assert has_element?(view, ~s(#routing-task-lanes-0-definition[value="Screens."]))

      # A collision is refused on that branch, and in the list beside it.
      render_hook(view, "profile_task", %{"op" => "rename", "task" => "0", "name" => "Review"})
      assert has_element?(view, "#routing-flow-lane-0-refused", "already named review")
      assert has_element?(view, "#routing-task-lanes-0-sent", "already named review")
      assert has_element?(view, "#routing-flow-lane-0-name[value=screens_ui]")

      # The sub-agent branch, then removing a task.
      view |> element("#routing-flow-add-subagent") |> render_click()

      assert has_element?(
               view,
               "#routing-flow .hakushi-node[data-id=lane-5]",
               "Sub-agent requests"
             )

      refute has_element?(view, "#routing-flow-add-subagent")
      assert has_element?(view, "#routing-task-lanes-5", "Sub-agent requests")

      # The sub-agent branch opened as it was added; Done closes it.
      assert has_element?(view, "#routing-flow-lane-5-toggle[aria-expanded=true]")
      open_branch(view, 5)
      refute has_element?(view, "#routing-flow-lane-5-remove")

      open_branch(view, 1)
      view |> element("#routing-flow-lane-1-remove") |> render_click()
      assert canvas_names(view) == ["screens_ui", "ui_work", "architecture_work", "docs"]
      refute has_element?(view, "#routing-flow-lane-0-refused")
      refute has_element?(view, "#routing-flow [aria-expanded=true]")

      for index <- 1..4, do: lane_models(view, index, [@fast])
      ConfigureReview.save_review(view)

      assert Enum.map(stored(name)["strategy"]["opts"]["tasks"], & &1["name"]) ==
               ~w(screens_ui ui_work architecture_work docs subagent)

      assert hd(stored(name)["strategy"]["opts"]["tasks"])["definition"] == "Screens."
    end

    test "drag from Models, reorder and remove on the canvas stage the draft and redraw both views",
         %{conn: conn} do
      name = task_profile()
      {:ok, view, _} = open_flow(conn, name)
      refute has_element?(view, "#review-bar")

      # A collapsed branch still takes a drop and reorders: its models are
      # Narabe's list, with each row's buttons.
      refute has_element?(view, "#routing-flow-lane-0-name")
      # FlowDrop takes a drop only where data-palette is the string "true".
      assert has_element?(
               view,
               ~s(#routing-flow-lane-0-drop[phx-hook=FlowDrop][data-palette="true"])
             )

      # A drop from Models: the branch's FlowDrop hook sends add_target.
      render_hook(view, "profile_task", %{
        "op" => "add_target",
        "task" => "0",
        "target" => encode(@fast)
      })

      assert canvas_order(view, 0) == ["smart", "fast"]
      assert lane_order(view, 0) == ["smart", "fast"]
      assert has_element?(view, "#review-bar-count", "1 unsaved change")

      # A drag within the branch, as the hook reports it.
      move_models(view, "routing-flow-lane-0-models", encode(@fast),
        parent: "0",
        before: encode(@smart)
      )

      assert canvas_order(view, 0) == ["fast", "smart"]

      # The keyboard path: the row's own Later and Remove buttons.
      view
      |> element(
        ~s(#routing-flow-lane-0-target-edit-local-fast button[phx-value-direction="down"])
      )
      |> render_click()

      assert canvas_order(view, 0) == ["smart", "fast"]
      assert lane_order(view, 0) == ["smart", "fast"]

      view
      |> element(
        ~s(#routing-flow-lane-0-target-edit-local-fast button[phx-value-op="remove_target"])
      )
      |> render_click()

      assert canvas_order(view, 0) == ["smart"]

      # The branch's Add choice is the same edit without a drag, once open.
      refute has_element?(view, "#routing-flow-lane-1-add")
      open_branch(view, 1)

      view
      |> element("#routing-flow-lane-1-add")
      |> render_change(%{"op" => "add_target", "task" => "1", "target" => encode(@smart)})

      assert canvas_order(view, 1) == ["fast", "smart"]
      assert has_element?(view, "#routing-profile-view-flow[aria-current]")

      ConfigureReview.save_review(view)

      assert [%{"targets" => [@smart]}, %{"targets" => [@fast, @smart]}] =
               stored(name)["strategy"]["opts"]["tasks"]
    end

    test "a name that starts with a digit is refused beside its field, in either editor",
         %{conn: conn} do
      {:ok, view, _} = open_flow(conn, task_profile())

      # Add task: nothing is added, and the reason is beside the field.
      render_hook(view, "profile_task", %{"op" => "add", "name" => "2nd pass"})

      assert has_element?(
               view,
               "#routing-flow-add-task-refused",
               ~s("2nd pass" starts with a digit.)
             )

      assert canvas_names(view) == ["ui", "review"]

      # A rename on the flow: the branch stays open on its field, saying why.
      render_hook(view, "profile_task", %{"op" => "rename", "task" => "1", "name" => "2nd pass"})
      assert has_element?(view, "#routing-flow-lane-1-toggle[aria-expanded=true]")
      assert has_element?(view, "#routing-flow-lane-1-refused", "starts with a digit")
      assert has_element?(view, "#routing-flow-lane-1-name[value=review][aria-invalid=true]")
      assert has_element?(view, "#routing-task-lanes-1-sent", "starts with a digit")

      # Done closes it, and lets the refusal go.
      open_branch(view, 1)
      refute has_element?(view, "#routing-flow-lane-1-refused")
      refute has_element?(view, "#routing-flow-lane-1-name")

      # The list editor's own name field is refused the same way.
      view
      |> form("#routing-profile-form", profile: %{tasks: %{"0" => %{name: "3d views"}}})
      |> render_change()

      assert has_element?(view, "#routing-task-lanes-0-sent", ~s("3d views" starts with a digit.))
      assert has_element?(view, "#routing-task-lanes-0-name[aria-invalid=true]")
      assert canvas_names(view) == ["ui", "review"]
    end

    test "Done closes its own branch only, and the open branch outlives an address patch",
         %{conn: conn} do
      name = task_profile()
      {:ok, view, _} = open_flow(conn, name)

      # Branch 0 is kept open by a refused name while branch 1 is opened.
      render_hook(view, "profile_task", %{"op" => "rename", "task" => "0", "name" => "2nd pass"})
      open_branch(view, 1)
      assert has_element?(view, "#routing-flow-lane-0-toggle[aria-expanded=true]")
      assert has_element?(view, "#routing-flow-lane-1-toggle[aria-expanded=true]")

      # Done on branch 0 closes branch 0, not branch 1.
      open_branch(view, 0)
      assert has_element?(view, "#routing-flow-lane-0-toggle[aria-expanded=false]")
      assert has_element?(view, "#routing-flow-lane-1-toggle[aria-expanded=true]")

      # Show activity patches the address; the open branch and a refusal stay.
      render_hook(view, "profile_task", %{"op" => "rename", "task" => "0", "name" => "3d"})
      view |> element("#routing-flow-activity-toggle") |> render_click()
      assert has_element?(view, "#routing-flow-lane-1-toggle[aria-expanded=true]")
      assert has_element?(view, "#routing-flow-lane-0-refused", "starts with a digit")
    end

    test "Add task's refusal goes once another edit may have made it untrue", %{conn: conn} do
      {:ok, view, _} = open_flow(conn, task_profile())

      render_hook(view, "profile_task", %{"op" => "add", "name" => "review"})
      assert has_element?(view, "#routing-flow-add-task-refused", "already named review")

      # Renaming the task that held the name frees it: the reason goes.
      render_hook(view, "profile_task", %{"op" => "rename", "task" => "1", "name" => "audit"})
      refute has_element?(view, "#routing-flow-add-task-refused")
      assert canvas_names(view) == ["ui", "audit"]
    end

    test "a saved profile's name cannot be staged, as a whole or as its prefix and rest",
         %{conn: conn} do
      name = task_profile()
      {:ok, view, _} = open_flow(conn, name)

      render_hook(view, "profile_change", %{
        "profile" => %{"name_prefix" => "ixway/", "name_suffix" => "renamed"}
      })

      refute has_element?(view, "#review-bar")
      assert has_element?(view, "#routing-profile-title", name)
    end

    test "a model from another branch or outside the profile, and Hakushi's own edits, are refused",
         %{conn: conn} do
      name = task_profile()
      {:ok, view, _} = open_flow(conn, name)
      before = Hakushi.Test.nodes(view, "routing-flow")

      # Branch 1's model in branch 0's order: a drop from another branch.
      move_models(view, "routing-flow-lane-0-models", encode(@fast),
        parent: "0",
        before: encode(@smart)
      )

      render_hook(view, "profile_task", %{
        "op" => "add_target",
        "task" => "0",
        "target" => Jason.encode!(["elsewhere", "big"])
      })

      render_hook(view, "profile_task", %{
        "op" => "add_target",
        "task" => "7",
        "target" => encode(@fast)
      })

      assert canvas_order(view, 0) == ["smart"]
      assert canvas_order(view, 1) == ["fast"]
      refute has_element?(view, "#review-bar")

      assert {:error, _} = Hakushi.Test.connect(view, "routing-flow", "lane-1", "lane-0")
      assert {:error, _} = Hakushi.Test.remove(view, "routing-flow", nodes: ["lane-1"])
      assert Hakushi.Test.nodes(view, "routing-flow") == before
      # A move only moves the node: nothing is staged.
      assert :ok = Hakushi.Test.move(view, "routing-flow", "lane-0", {900, 900})
      refute has_element?(view, "#review-bar")

      assert stored(name)["strategy"]["opts"]["tasks"] |> Enum.map(& &1["targets"]) == [
               [@smart],
               [@fast]
             ]
    end

    test "a viewer who cannot edit sees the route and its settings without controls" do
      draft = %{
        "name" => "ixway/view",
        "targets" => [@fast, @smart],
        "mode" => "shadow",
        "strategy" => %{
          "module" => "Ixway.Gateway.Routing.TaskIntent",
          "opts" => %{"tasks" => [%{"name" => "ui", "targets" => [@fast]}]}
        }
      }

      html =
        render_component(&IxwayWeb.RoutingFlowComponents.flow/1,
          draft: draft,
          targets: [],
          editable: false,
          models: [{"edit-local / big", Jason.encode!(["edit-local", "big"])}]
        )

      for control <- [
            ~s(phx-hook="FlowField"),
            ~s(phx-hook="FlowPalette"),
            "draggable",
            "remove_target",
            "profile_move",
            "<select",
            "<input",
            "<textarea",
            "profile_branch",
            "routing-flow-add-task",
            ~s(id="routing-flow-mode"),
            ~s(id="routing-flow-strategy")
          ] do
        refute html =~ control, control
      end

      # A read-only branch takes no drop, and a press on its models arranges
      # the canvas like any other part of the node.
      drop = html |> LazyHTML.from_fragment() |> LazyHTML.query("[phx-hook=FlowDrop]")
      assert LazyHTML.attribute(drop, "data-palette") == ["false"]
      assert LazyHTML.attribute(drop, "data-hakushi-nodrag") == []

      lists = html |> LazyHTML.from_fragment() |> LazyHTML.query("[phx-hook=Narabe]")
      configs = lists |> LazyHTML.attribute("data-config") |> Enum.map(&Jason.decode!/1)
      assert configs != []
      assert Enum.all?(configs, & &1["readonly"])

      assert html =~ "routing-flow-setting-mode"
      assert html =~ "routing-flow-setting-pin"

      # A viewer may still arrange the canvas (drag nodes; nothing else),
      # and put it back.
      config =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#routing-flow [data-config]")
        |> LazyHTML.attribute("data-config")
        |> hd()
        |> Jason.decode!()

      assert %{"readonly" => true, "arrange" => true, "fit" => false} = config
      assert html =~ ~s(id="routing-flow-reset-layout")
    end
  end

  describe "the saved profile's week on the flow (ADR-0288 decision 7)" do
    defp task_week_profile do
      save_profile(%{
        "strategy" => %{
          "module" => "Ixway.Gateway.Routing.TaskIntent",
          "opts" => %{
            "tasks" => [
              %{"name" => "ui", "targets" => [@smart]},
              %{"name" => "review", "targets" => [@fast]}
            ]
          }
        }
      })
    end

    defp task_decision(name, label, source, fallback \\ nil) do
      %{
        "intent" => name,
        "strategy" => %{
          "module" => "Ixway.Gateway.Routing.TaskIntent",
          "mode" => "shadow",
          "agrees" => true,
          "ranked" => [],
          "replay" => %{
            "strategy" => "task_intent",
            "version" => 1,
            "fallback" => fallback,
            "feature_values" => %{"label" => label, "source" => source}
          }
        }
      }
    end

    defp seed_week(name) do
      key = Decisions.key()
      for _ <- 1..3, do: Decisions.seed(key, task_decision(name, "ui", "header"))
      Decisions.seed(key, task_decision(name, "ui", "judge"))
      Decisions.seed(key, task_decision(name, "review", "carried"))
      for _ <- 1..2, do: Decisions.seed(key, task_decision(name, nil, nil, "no_label"))
    end

    # Counts each read of a lane week, from whichever process makes it.
    defp count_lane_reads do
      test = self()
      handler = "lane-reads-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:ixway, :repo, :query],
        fn _event, _measurements, %{query: sql}, _config ->
          if sql =~ "'feature_values'->>'label'", do: send(test, :lane_read)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    defp lane_reads(count \\ 0) do
      receive do
        :lane_read -> lane_reads(count + 1)
      after
        0 -> count
      end
    end

    defp activity_text(view, id),
      do:
        view
        |> element("#routing-flow-#{id}-activity")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text()

    test "the canvas is drawn first, then its lanes fill in from the saved profile's week", %{
      conn: conn
    } do
      name = task_week_profile()
      seed_week(name)

      {:ok, view, html} = open_activity(conn, name)

      # The first render already has the canvas, the strip's numbers on its
      # stages, and the lanes still being read.
      assert html =~ ~s(id="routing-flow")
      assert html =~ "Reading the last seven days"
      assert activity_text(view, "start") =~ ~r/7\s*requests/

      render_async(view)

      assert activity_text(view, "lane-0") =~ ~r/4\s*labelled · header 3 · judged 1/
      assert activity_text(view, "lane-1") =~ ~r/1\s*labelled · carried 1/
      assert activity_text(view, "lane-otherwise") =~ ~r/2\s*fell back · no label 2/
      assert activity_text(view, "decision") =~ "Shadow 7"
      refute render(view) =~ "Reading the last seven days"

      # What the numbers are, and are not.
      assert has_element?(
               view,
               "#routing-flow-activity-note",
               "Last 7 days of the saved profile's recorded decisions"
             )

      assert has_element?(
               view,
               "#routing-flow-activity-note",
               "not whether a task was labelled right"
             )

      assert has_element?(view, "#routing-flow-activity-note", "declared order was sent")
    end

    test "editing the draft does not read the week again, and a new branch has no data yet", %{
      conn: conn
    } do
      name = task_week_profile()
      seed_week(name)
      count_lane_reads()

      {:ok, view, _html} = open_activity(conn, name)
      render_async(view)
      assert lane_reads() == 1

      # Rename `ui` and add a lane, in the list and on the canvas.
      view
      |> form("#routing-profile-form", profile: %{tasks: %{"0" => %{"name" => "screens"}}})
      |> render_change()

      view |> element("#routing-task-lanes-add") |> render_click()

      assert activity_text(view, "lane-0") =~ "No data yet: new in this draft"
      assert activity_text(view, "lane-2") =~ "No data yet: new in this draft"
      assert activity_text(view, "lane-1") =~ ~r/1\s*labelled/
      assert activity_text(view, "decision") =~ "Not in this draft: ui 4"
      assert has_element?(view, "#routing-flow-activity-draft", "Draft replay")

      # List and back, and activity off and on, reuse what was read.
      view |> element("#routing-profile-view-list") |> render_click()
      view |> element("#routing-profile-view-flow") |> render_click()
      view |> element("#routing-flow-activity-toggle", "Hide activity") |> render_click()
      refute has_element?(view, ".ix-flow-activity")
      refute has_element?(view, "#routing-flow-activity-note")
      view |> element("#routing-flow-activity-toggle", "Show activity") |> render_click()
      render_async(view)
      assert has_element?(view, "#routing-flow-lane-1-activity")

      assert lane_reads() == 0
    end

    test "an ordinary profile shows the strip's numbers on its stages and reads no lanes", %{
      conn: conn
    } do
      name = save_profile(%{})
      key = Decisions.key()
      for _ <- 1..2, do: Decisions.seed(key, %{"intent" => name})
      count_lane_reads()

      {:ok, view, _html} = open_activity(conn, name)
      render_async(view)

      assert activity_text(view, "start") =~ ~r/2\s*requests/
      assert activity_text(view, "end") =~ ~r/2\s*dispatched/
      # The pin's number goes on its setting, beside the flow.
      assert has_element?(
               view,
               "#routing-flow-setting-pin .ix-flow-setting-activity",
               "chosen by a session pin"
             )

      assert lane_reads() == 0
    end

    test "activity is off until asked for, and reads nothing until then", %{conn: conn} do
      name = task_week_profile()
      seed_week(name)
      count_lane_reads()

      {:ok, view, _html} = open_flow(conn, name)
      render_async(view)

      refute has_element?(view, ".ix-flow-activity")
      refute has_element?(view, "#routing-flow-activity-note")
      assert lane_reads() == 0

      view |> element("#routing-flow-activity-toggle", "Show activity") |> render_click()
      render_async(view)

      assert has_element?(view, "#routing-flow-lane-0-activity")
      assert lane_reads() == 1
    end

    test "a profile with nothing recorded says no data, and a new one shows none", %{conn: conn} do
      name = task_week_profile()
      {:ok, view, _html} = open_activity(conn, name)
      render_async(view)

      assert activity_text(view, "start") =~ "No requests in the last seven days"
      assert activity_text(view, "lane-0") =~ "No decisions in the last seven days"
      refute has_element?(view, "#routing-flow-lane-0-activity .ix-flow-n")

      {:ok, view, _html} =
        live(conn, "/configure/routing?" <> URI.encode_query(profile: "new", view: "flow"))

      refute has_element?(view, ".ix-flow-activity")
      refute has_element?(view, "#routing-flow-activity")
    end

    test "a role without gateway configuration sees no numbers", %{conn: conn, user: user} do
      name = task_week_profile()
      seed_week(name)
      Repo.update!(Ecto.Changeset.change(user, role: "finance"))
      count_lane_reads()

      assert {:error, {kind, _}} = open_activity(conn, name)
      assert kind in [:redirect, :live_redirect]
      assert lane_reads() == 0
    end
  end

  defp open_flow(conn, name),
    do: live(conn, "/configure/routing?" <> URI.encode_query(profile: name, view: "flow"))

  defp open_activity(conn, name),
    do:
      live(
        conn,
        "/configure/routing?" <> URI.encode_query(profile: name, view: "flow", activity: "on")
      )
end
