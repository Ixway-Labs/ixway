defmodule IxwayWeb.Configure.RoutingFlowTest do
  @moduledoc """
  The routing profile's flow (ADR-0288) as a graph, without a LiveView: the
  route a request takes (Start, Models, the Decision, Task intent's
  branches, End and any Fallback), the settings beside it, and the saved
  profile's activity, all from the draft.
  """
  use ExUnit.Case, async: true

  alias Hakushi.Graph
  alias Ixway.Gateway.Routing.{Catalog, Declared, TaskIntent}
  alias IxwayWeb.Configure.{RoutingFlow, RoutingProfiles}
  alias IxwayWeb.RoutingStrategies

  @fast %{"backend" => "flow-local", "model" => "fast"}
  @smart %{"backend" => "flow-local", "model" => "smart"}
  @spare %{"backend" => "flow-local", "model" => "spare"}

  defp draft(overrides \\ %{}) do
    Map.merge(
      %{
        "name" => "ixway/flow",
        "capability" => "standard",
        "targets" => [@fast, @smart],
        "mode" => "shadow",
        "pin" => true,
        "requested_tier" => "floor",
        "strategy" => %{"module" => "Ixway.Gateway.Routing.Declared", "opts" => %{}}
      },
      overrides
    )
  end

  defp task_intent(opts, overrides \\ %{}) do
    draft(
      Map.merge(
        %{"strategy" => %{"module" => "Ixway.Gateway.Routing.TaskIntent", "opts" => opts}},
        overrides
      )
    )
  end

  # The facts `Ixway.Routing.Readiness.targets/1` gives, for a draft's models.
  defp facts(draft, cooling \\ %{}) do
    for %{"backend" => backend, "model" => model} = target <- draft["targets"] do
      %{
        backend: backend,
        model: model,
        class: nil,
        local: true,
        enabled: true,
        price: :priced,
        cooling_ms: Map.get(cooling, model, 0),
        latency: nil,
        fallback_for: for({trigger, ^target} <- draft["fallbacks"] || %{}, do: trigger)
      }
    end
  end

  defp ids(graph), do: graph |> Graph.nodes() |> Enum.map(& &1.id)
  defp ends(graph), do: graph |> Graph.edges() |> Enum.map(&{&1.source, &1.target})
  defp data(graph, id), do: Graph.node(graph, id).data
  defp at(graph, id), do: Graph.node(graph, id)

  defp four_tasks do
    task_intent(%{
      "tasks" =>
        for(
          name <- ~w(ui_work architecture_work review docs),
          do: %{"name" => name, "definition" => "Work of #{name}.", "targets" => [@smart, @fast]}
        ) ++ [%{"name" => "subagent", "targets" => [@fast]}]
    })
  end

  test "an ordinary profile is a trunk of Start, Models and the strategy, then End" do
    draft = draft()
    graph = RoutingFlow.graph(draft, facts(draft))

    assert ids(graph) == ~w(start models decision end)

    assert ends(graph) == [
             {"start", "models"},
             {"models", "decision"},
             {"decision", "end"}
           ]

    nodes = Graph.nodes(graph)
    # Not locked: a person may drag a node to arrange the canvas
    # (`readonly={:arrange}`); the profile never moves with it.
    refute Enum.any?(nodes, & &1.locked), "a node can be dragged"

    # No size: Hakushi holds a node with a `width` at the height it first
    # measured, so a node that grows with an edit would spill over the next.
    assert Enum.all?(nodes, &(is_nil(&1.width) and is_nil(&1.height)))

    # Start over Models over the decision in the first column; then End.
    assert at(graph, "start").x == at(graph, "models").x
    assert at(graph, "models").x == at(graph, "decision").x

    assert at(graph, "start").y + RoutingFlow.node_height(at(graph, "start")) <
             at(graph, "models").y

    assert at(graph, "models").y + RoutingFlow.node_height(at(graph, "models")) <
             at(graph, "decision").y

    assert at(graph, "decision").x < at(graph, "end").x

    # Nothing that is a setting is drawn as a step.
    for id <- ~w(who eligibility floor cooldowns pin dispatch reserves),
        do: refute(Graph.node(graph, id), id)
  end

  test "each node says what the draft sets, in the editor's words" do
    draft = draft(%{"display_name" => "Flow", "fallbacks" => %{"safety" => @smart}})
    graph = RoutingFlow.graph(draft, facts(draft))

    assert %{name: "ixway/flow", mono: true, listed: "Listed as Flow"} = data(graph, "start")

    assert %{rows: [fast, smart]} = data(graph, "models")
    assert %{model: "fast", reserve: false} = fast
    # A fallback reserve is in the profile's order, marked, never dragged.
    assert %{model: "smart", reserve: true} = smart

    assert %{label: "Strategy", value: "Declared order", summary: summary, sources: nil} =
             data(graph, "decision")

    assert summary == RoutingStrategies.summary(Declared)

    assert %{
             value: "Sent to the first available model",
             line: "Shadow: in declared order"
           } =
             data(graph, "end")

    enforced = draft(%{"mode" => "enforce"})

    assert %{line: "In the decision's order"} =
             data(RoutingFlow.graph(enforced, facts(enforced)), "end")
  end

  test "Fallback is drawn only when a reserve is set, under End as its failure branch" do
    assert "fallback" not in ids(RoutingFlow.graph(draft()))

    draft =
      draft(%{"targets" => [@fast, @smart, @spare], "fallbacks" => %{"capacity" => @spare}})

    graph = RoutingFlow.graph(draft, facts(draft))

    assert List.last(ids(graph)) == "fallback"
    assert {"end", "fallback"} in ends(graph)

    assert %{label: "Fallback", lines: ["Provider unavailable: flow-local / spare"]} =
             data(graph, "fallback")

    assert at(graph, "fallback").x == at(graph, "end").x
    assert at(graph, "fallback").y > at(graph, "end").y

    edge = Enum.find(Graph.edges(graph), &(&1.target == "fallback"))
    assert edge.marker == "dot"
  end

  test "Task intent classifies, fans out to a branch per task and Otherwise, then ends" do
    draft =
      task_intent(%{
        "tasks" => [
          %{"name" => "ui", "definition" => "Building screens.", "targets" => [@smart, @fast]},
          %{"name" => "subagent", "targets" => [@fast]},
          %{"name" => "review", "definition" => "Reading diffs.", "targets" => [@smart]}
        ]
      })

    graph = RoutingFlow.graph(draft, facts(draft))

    # The sub-agent branch is drawn after the ordinary ones, as in the list.
    assert ids(graph) ==
             ~w(start models decision lane-0 lane-2 lane-1 lane-otherwise end)

    edges = ends(graph)

    for lane <- ~w(lane-0 lane-1 lane-2 lane-otherwise) do
      assert {"decision", lane} in edges
      assert {lane, "end"} in edges
    end

    refute {"decision", "end"} in edges

    assert %{kind: :task, name: "ui", problem: nil, chips: chips} = data(graph, "lane-0")

    assert Enum.map(chips, &{&1.backend, &1.model}) == [
             {"flow-local", "smart"},
             {"flow-local", "fast"}
           ]

    assert %{kind: :subagent, label: "Sub-agent requests"} = data(graph, "lane-1")
    assert %{kind: :otherwise, label: "Otherwise", line: line} = data(graph, "lane-otherwise")
    assert line == "in declared order"

    # Branches stack in one column right of the decision, without overlap,
    # and End is right of them.
    lanes = for id <- ~w(lane-0 lane-2 lane-1 lane-otherwise), do: at(graph, id)
    assert lanes |> Enum.map(& &1.x) |> Enum.uniq() |> length() == 1
    assert hd(lanes).x > at(graph, "decision").x
    assert at(graph, "end").x > hd(lanes).x

    for [upper, lower] <- Enum.chunk_every(lanes, 2, 1, :discard) do
      assert lower.y >= upper.y + RoutingFlow.node_height(upper),
             "#{upper.id} and #{lower.id} overlap"
    end

    # Without a judge, the header and the sub-agent signal are the sources.
    assert %{label: "Classify task", value: "Task intent", sources: "Header · Agent"} =
             data(graph, "decision")
  end

  test "the classification names only the sources the options make possible" do
    tasks = [%{"name" => "ui", "definition" => "Screens.", "targets" => [@fast]}]

    sources = fn opts, mode ->
      draft = task_intent(Map.put(opts, "tasks", tasks), %{"mode" => mode})
      data(RoutingFlow.graph(draft, facts(draft)), "decision").sources
    end

    assert sources.(%{}, "shadow") == "Header"
    assert sources.(%{"judge" => "local"}, "shadow") == "Header · Judged · Carried"
    assert sources.(%{"judge" => "local", "discovery" => "off"}, "shadow") == "Header"

    assert sources.(%{"judge" => "local", "discovery" => "blocking"}, "enforce") ==
             "Header · Judged · Carried · Blocking"

    assert sources.(%{"judge" => "local", "discovery" => "blocking"}, "shadow") ==
             "Header · Judged · Carried · Blocking (Enforced only)"
  end

  test "a branch names what it still needs, and a model the profile no longer has" do
    draft =
      task_intent(%{
        "tasks" => [
          %{"name" => "ui", "targets" => []},
          %{"name" => "docs", "targets" => [@spare]}
        ]
      })

    graph = RoutingFlow.graph(draft, facts(draft))

    assert %{problem: problem, chips: []} = data(graph, "lane-0")
    assert problem =~ "target"

    assert %{problem: _needs, chips: [%{model: "spare", warn: "not a profile model"}]} =
             data(graph, "lane-1")
  end

  test "a Task intent profile with no tasks yet still draws Otherwise; a blank draft draws" do
    draft = task_intent(%{})
    graph = RoutingFlow.graph(draft, facts(draft))
    assert ids(graph) == ~w(start models decision lane-otherwise end)

    graph = RoutingFlow.graph(RoutingProfiles.blank())
    assert %{name: "New profile", mono: false} = data(graph, "start")
    assert %{rows: []} = data(graph, "models")
    assert ids(graph) == ~w(start models decision end)
  end

  test "editable nodes carry what their controls stage; the default draws only" do
    draft =
      task_intent(%{"tasks" => [%{"name" => "ui", "targets" => [@smart]}]}, %{
        "targets" => [@fast, @smart, @spare],
        "fallbacks" => %{"safety" => @spare}
      })

    catalogue = [
      {"flow-local / fast", RoutingProfiles.encode(@fast)},
      {"flow-local / other", Jason.encode!(["flow-local", "other"])}
    ]

    read_only = RoutingFlow.graph(draft, facts(draft), catalogue: catalogue)
    refute "add-task" in ids(read_only)
    assert %{editable: false, drag: false, add: []} = data(read_only, "models")
    assert %{editable: false, choices: []} = data(read_only, "decision")
    assert %{editable: false, add: []} = data(read_only, "lane-0")

    graph = RoutingFlow.graph(draft, facts(draft), editable: true, catalogue: catalogue)

    # Add task sits under the branches, joined to nothing.
    assert List.last(ids(graph) -- ["end", "fallback"]) == "add-task"
    refute Enum.any?(Graph.edges(graph), &("add-task" in [&1.source, &1.target]))
    assert %{full: false, subagent: false, refused: nil} = data(graph, "add-task")

    # Models: the catalogue's other models to add; each row knows the rest.
    assert %{editable: true, drag: true, add: [{"flow-local / other", _}], rows: rows} =
             data(graph, "models")

    assert hd(rows).others == Enum.map([@smart, @spare], &RoutingProfiles.encode/1)

    # The strategy choice is the catalogue's strategies, the chosen one first-class.
    assert %{editable: true, strategy: strategy, choices: choices} = data(graph, "decision")
    assert strategy == inspect(TaskIntent)
    assert Enum.map(choices, &elem(&1, 1)) == Enum.map(Catalog.display_order(), &inspect/1)

    # A branch adds only the primary models it does not hold: not the reserve.
    assert %{editable: true, index: 0, add: [{"flow-local / fast", fast}]} = data(graph, "lane-0")
    assert fast == RoutingProfiles.encode(@fast)

    # An ordinary profile drags nothing onto branches it does not have.
    plain = draft()
    graph = RoutingFlow.graph(plain, facts(plain), editable: true)
    assert %{drag: false, editable: true} = data(graph, "models")
    refute "add-task" in ids(graph)
  end

  test "the strategy choice carries the cards' status word where one shows" do
    readiness = %{
      Declared => %{status: :ready},
      TaskIntent => %{status: :limited},
      Ixway.Gateway.Routing.Live => %{status: :cannot_decide}
    }

    graph = RoutingFlow.graph(draft(), [], editable: true, readiness: readiness)

    choices =
      Map.new(data(graph, "decision").choices, fn {label, value, name} ->
        {value, {label, name}}
      end)

    assert choices[inspect(Declared)] == {"Declared order", "Declared order"}
    assert choices[inspect(TaskIntent)] == {"Task intent — Available with limits", "Task intent"}
    assert choices[inspect(Ixway.Gateway.Routing.Live)] == {"Live — Needs setup", "Live"}

    # The chosen strategy's choice shows its name alone (whole, at the
    # node's width); its status is a line under it.
    assert data(graph, "decision").status == nil

    chosen =
      RoutingFlow.graph(task_intent(%{}), [], editable: true, readiness: readiness)
      |> data("decision")

    assert chosen.status == "Available with limits"
  end

  test "a refused name is carried by its branch, or by Add task" do
    draft = task_intent(%{"tasks" => [%{"name" => "ui", "targets" => [@fast]}]})

    graph =
      RoutingFlow.graph(draft, facts(draft),
        editable: true,
        refusals: %{0 => "Another task is already named ui.", add: "other is reserved."}
      )

    assert %{refused: "Another task is already named ui."} = data(graph, "lane-0")
    assert %{refused: "other is reserved."} = data(graph, "add-task")

    # A refusal's lines are counted in the column, so nothing overlaps.
    plain = RoutingFlow.graph(draft, facts(draft), editable: true)

    assert RoutingFlow.node_height(at(graph, "lane-0")) >
             RoutingFlow.node_height(at(plain, "lane-0"))
  end

  test "the columns give each node room, and the canvas is sized to the picture at 100%" do
    plain = RoutingFlow.graph(draft())
    tasks = RoutingFlow.graph(four_tasks(), facts(four_tasks()), editable: true)

    assert RoutingFlow.height(plain) < RoutingFlow.height(tasks)

    # Every node fits inside the height the canvas is given, below the 40px
    # it opens the picture at and above its zoom controls.
    nodes = Graph.nodes(tasks)
    top = nodes |> Enum.map(& &1.y) |> Enum.min()

    for node <- nodes do
      assert node.y + RoutingFlow.node_height(node) - top + 40 + 64 <= RoutingFlow.height(tasks)
    end

    # Three columns, wide and well apart: the trunk (360), the branches
    # (360) and End (240), 72px between them. The canvas pans and zooms, so
    # the picture is not squeezed to fit a window.
    assert nodes |> Enum.map(& &1.x) |> Enum.uniq() |> Enum.sort() == [0, 432, 864]
    assert RoutingFlow.node_width("models") == 360
    assert RoutingFlow.node_width("lane") == 360
    assert RoutingFlow.node_width("end") == 240

    # The trunk starts no higher than the first branch, so it adds no height.
    assert at(tasks, "start").y >= at(tasks, "lane-0").y
    assert_apart(tasks)
  end

  test "nothing overlaps with no tasks yet, a branch with no model, refusals and long names" do
    model = %{
      "backend" => "cloudflare-workers-ai-production-account",
      "model" => "@cf/zai-org/glm-4.7-flash"
    }

    other = %{
      "backend" => "particle-inference-europe-west-dedicated",
      "model" => "particle-large-2026-10-preview-instruct"
    }

    # A profile with a Task intent and no task yet, then a sub-agent branch
    # with no model, both models with long names.
    empty = task_intent(%{"tasks" => []}, %{"name" => "ixway/test", "targets" => [model, other]})

    subagent =
      task_intent(%{"tasks" => [%{"name" => "subagent", "targets" => []}]}, %{
        "name" => "ixway/test",
        "targets" => [model, other]
      })

    for draft <- [empty, subagent], open <- [nil, 0] do
      graph =
        RoutingFlow.graph(draft, facts(draft),
          editable: true,
          new: true,
          open: open,
          refusals: %{add: "\"2bad\" starts with a digit. " <> String.duplicate("A reason. ", 8)}
        )

      assert_apart(graph)
      # End takes Otherwise (and the sub-agent branch) on their own inlets.
      assert length(data(graph, "end").inlets) ==
               length(for %{type: "lane"} <- Graph.nodes(graph), do: 1)
    end

    # The read-only render of the same, and an ordinary profile.
    assert_apart(RoutingFlow.graph(subagent, facts(subagent)))
    assert_apart(RoutingFlow.graph(draft(%{"targets" => [model, other]}), []))
  end

  test "a node someone moved keeps its place through every re-draw; the rest make way" do
    draft = four_tasks()
    moved = %{"lane-0" => {1400, 900}, "start" => {-300, -200.5}}
    graph = RoutingFlow.graph(draft, facts(draft), editable: true, positions: moved)

    assert {at(graph, "lane-0").x, at(graph, "lane-0").y} == {1400, 900}
    assert {at(graph, "start").x, at(graph, "start").y} == {-300, -200.5}

    # An edit re-draws the graph from the draft: a branch opened (taller),
    # a task added. The moved nodes stay; every other node keeps its own
    # column, and none covers another.
    added =
      task_intent(%{
        "tasks" =>
          draft["strategy"]["opts"]["tasks"] ++
            [%{"name" => "new_one", "targets" => [@fast]}]
      })

    for graph <- [
          RoutingFlow.graph(draft, facts(draft), editable: true, open: 1, positions: moved),
          RoutingFlow.graph(added, facts(added), editable: true, open: 5, positions: moved)
        ] do
      assert {at(graph, "lane-0").x, at(graph, "lane-0").y} == {1400, 900}
      assert at(graph, "lane-1").x == 432
      assert_apart(graph)
    end

    # A branch moved off its column: End no longer lines up with the
    # branches, so it takes every branch's edge on one handle.
    assert data(graph, "end").inlets == []

    assert for(%{target: "end"} = edge <- Graph.edges(graph), do: edge.target_handle)
           |> Enum.uniq() == [nil]

    # A node not moved that would land on one that was is put below it.
    onto = %{"end" => {432, 0}}
    graph = RoutingFlow.graph(draft, facts(draft), editable: true, positions: onto)
    assert {at(graph, "end").x, at(graph, "end").y} == {432, 0}
    assert at(graph, "lane-0").x == 432
    assert at(graph, "lane-0").y >= RoutingFlow.node_height(at(graph, "end"))
    assert_apart(graph)

    # Places of nodes the graph does not have, or not numbers, are ignored.
    assert RoutingFlow.graph(draft(), [], positions: %{"lane-9" => {1, 1}, "end" => {"x", 1}}) ==
             RoutingFlow.graph(draft(), [])
  end

  test "an editable branch is collapsed to its name and models until it is opened" do
    draft = four_tasks()
    collapsed = RoutingFlow.graph(draft, facts(draft), editable: true)
    opened = RoutingFlow.graph(draft, facts(draft), editable: true, open: 1)

    for index <- 0..4, do: refute(data(collapsed, "lane-#{index}").open)
    assert data(opened, "lane-1").open
    refute data(opened, "lane-0").open

    # Its fields are counted only when open, so the column is shorter closed.
    assert RoutingFlow.node_height(at(opened, "lane-1")) >
             RoutingFlow.node_height(at(collapsed, "lane-1")) + 50

    assert RoutingFlow.height(opened) > RoutingFlow.height(collapsed)

    # A branch whose name was refused stays open, so its field shows why.
    refused = RoutingFlow.graph(draft, facts(draft), editable: true, refusals: %{2 => "No."})
    assert data(refused, "lane-2").open

    # A viewer who cannot edit has nothing to open.
    read_only = RoutingFlow.graph(draft, facts(draft), open: 1)
    refute data(read_only, "lane-1").open
  end

  test "End takes each branch's edge on its own inlet, level with that branch" do
    draft = four_tasks()
    graph = RoutingFlow.graph(draft, facts(draft), editable: true, open: 0)
    finish = at(graph, "end")
    lanes = for %{type: "lane"} = lane <- Graph.nodes(graph), do: lane

    into_end = for %{target: "end"} = edge <- Graph.edges(graph), do: edge
    assert length(into_end) == length(lanes)
    assert into_end |> Enum.map(& &1.target_handle) |> Enum.uniq() |> length() == length(lanes)

    for %{id: id, y: y} <- lanes do
      edge = Enum.find(into_end, &(&1.source == id))
      inlet = Enum.find(finish.data.inlets, &(&1.id == edge.target_handle))
      # The branch's anchor and End's inlet are at the same height.
      assert finish.y + inlet.top == y + RoutingFlow.anchor()
      assert edge.path == "straight"
    end

    # End runs from the first branch to the last one's anchor and below.
    assert finish.y == at(graph, "lane-0").y
    assert RoutingFlow.node_height(finish) >= at(graph, "lane-otherwise").y + RoutingFlow.anchor()

    # An ordinary profile's End has its one edge, from the decision.
    plain = RoutingFlow.graph(draft(), facts(draft()))
    assert [%{target_handle: nil}] = for(%{target: "end"} = e <- Graph.edges(plain), do: e)
    assert data(plain, "end").inlets == []
  end

  test "a long name, model or provider wraps and is counted, never cut" do
    model = %{
      "backend" => "particle-inference-europe-west-dedicated",
      "model" => "particle-large-2026-10-preview-instruct"
    }

    draft =
      task_intent(
        %{
          "tasks" => [
            %{"name" => "ui", "targets" => [model, @fast]},
            %{"name" => "docs", "targets" => [@fast]}
          ]
        },
        %{"name" => "ixway/" <> String.duplicate("n", 50), "targets" => [model, @fast]}
      )

    graph = RoutingFlow.graph(draft, facts(draft), editable: true)

    short =
      task_intent(%{
        "tasks" => [
          %{"name" => "ui", "targets" => [@fast, @smart]},
          %{"name" => "docs", "targets" => [@fast]}
        ]
      })

    plain = RoutingFlow.graph(short, facts(short), editable: true)

    for id <- ~w(start models lane-0) do
      assert RoutingFlow.node_height(at(graph, id)) > RoutingFlow.node_height(at(plain, id)), id
    end

    # A model row's words have the column less its rank and its buttons:
    # 360 - 30 - 30 - 84. A Workers AI model fits on one line; a longer one
    # breaks after a hyphen, as the browser breaks it.
    assert RoutingFlow.text_lines([{"@cf/zai-org/glm-4.7-flash", 7.8}], 216) == 1
    assert RoutingFlow.text_lines([{"particle-large-2026-10-preview-instruct", 7.8}], 216) == 2
    # A word wider than a line is broken anywhere.
    assert RoutingFlow.text_lines([{String.duplicate("a", 60), 7.8}], 216) == 3
    # A 32-character task name (14px mono) fits beside its Edit button.
    assert RoutingFlow.text_lines([{String.duplicate("a", 32), 8.4}], 360 - 30 - 60) == 1
  end

  # No two nodes' boxes (their widths, and their heights as estimated)
  # overlap.
  defp assert_apart(graph) do
    boxes =
      for node <- Graph.nodes(graph) do
        {node.id, node.x, node.y, node.x + RoutingFlow.node_width(node.type),
         node.y + RoutingFlow.node_height(node)}
      end

    for {a, ax, ay, ar, ab} <- boxes, {b, bx, by, br, bb} <- boxes, a < b do
      refute ax < br and bx < ar and ay < bb and by < ab, "#{a} overlaps #{b}"
    end
  end

  describe "settings beside the flow" do
    test "a default profile names its pin, requested tier and minimum quality only" do
      settings = RoutingFlow.settings(draft(), facts(draft()))

      assert Enum.map(settings, &{&1.id, &1.label, &1.value, &1.href}) == [
               {"pin", "Session pin", "On", "#profile_pin"},
               {"tier", "Requested tier", "Minimum", "#profile_requested_tier"},
               {"quality", "Minimum quality", "Standard", "#routing-floor"}
             ]
    end

    test "each limit that says something is a setting linked to its list control" do
      draft =
        draft(%{
          "pin" => false,
          "requested_tier" => "hint",
          "capability" => "frontier",
          "residency" => "local_only",
          "placement" => "shadow",
          "latency" => "interactive",
          "max_cost_per_mtok" => 2.5,
          "display_name" => "Fast lane"
        })

      settings = RoutingFlow.settings(draft, facts(draft, %{"smart" => 3_000}))

      assert Enum.map(settings, &{&1.id, &1.value, &1.href}) == [
               {"pin", "Off", "#profile_pin"},
               {"tier", "Hint only", "#profile_requested_tier"},
               {"quality", "Frontier", "#routing-floor"},
               {"location", "Local only", "#profile_location"},
               {"placement", "Shadow", "#profile_placement"},
               {"latency", "Interactive", "#profile_latency_kind"},
               {"cost", "$2.50 / 1M", "#profile_max_cost_per_mtok"},
               {"cooldowns", "Cooling now: smart", "#routing-profile-models"},
               {"listed", "Fast lane", "#profile_display_name"}
             ]

      assert Enum.find(settings, &(&1.id == "cooldowns")).warn
    end

    test "an Enforced Task intent profile keeps one pin per task" do
      draft =
        task_intent(%{"tasks" => [%{"name" => "ui", "targets" => [@fast]}]}, %{
          "mode" => "enforce"
        })

      assert %{value: "On, one per task"} = hd(RoutingFlow.settings(draft, facts(draft)))
    end
  end

  describe "activity (ADR-0288 decision 7)" do
    # `Pipeline.profile/2`'s summary, as the editor already holds it.
    defp week(overrides \\ %{}) do
      Map.merge(
        %{
          requests: 40,
          since: DateTime.utc_now(),
          named_by: [{"intent", 30}, {"key_default_intent", 10}],
          excluded: %{requests: 3, reasons: [{"cooldown", 2}, {"cost_ceiling", 1}]},
          strategy: %{
            ranked: 40,
            enforced: 0,
            decided: 25,
            declined: 0,
            fell_back: [{"no_label", 15}],
            agreed: 30
          },
          floor_reinstated: 4,
          pinned: 12,
          failover: 1,
          dispatched: [{@fast, 30}, {@smart, 10}],
          enforced: nil
        },
        overrides
      )
    end

    # `Pipeline.tasks/2`'s summary.
    defp tasks_week do
      %{
        since: DateTime.utc_now(),
        decisions: 40,
        modes: %{"shadow" => 40},
        lanes: %{
          "ui" => %{requests: 20, sources: [{"header", 12}, {"judge", 8}]},
          "review" => %{requests: 5, sources: [{"carried", 5}]}
        },
        fell_back: 15,
        fallbacks: [{"no_label", 10}, {"low_confidence", 4}, {"stale", 1}]
      }
    end

    defp saved_tasks(names),
      do: task_intent(%{"tasks" => for(n <- names, do: %{"name" => n, "targets" => [@fast]})})

    defp activity(saved, tasks) do
      %{
        pipeline: week(),
        tasks: tasks,
        saved: saved,
        saved_tasks: for(%{"name" => n} <- RoutingProfiles.tasks(saved), do: n)
      }
    end

    test "without activity nothing carries any; with it, nodes and settings the strip's" do
      draft = draft()

      for node <- Graph.nodes(RoutingFlow.graph(draft, facts(draft))),
          do: assert(is_nil(node.data[:activity]), node.id)

      assert Enum.all?(RoutingFlow.settings(draft, facts(draft)), &is_nil(&1.activity))

      activity = %{pipeline: week(), tasks: nil, saved: draft, saved_tasks: []}
      graph = RoutingFlow.graph(draft, facts(draft), activity: activity)

      # The strip's own words for each step.
      assert %{n: 40, unit: "requests", sub: [named, default]} = data(graph, "start").activity
      assert named == IxwayWeb.RoutingVerdict.via_label("intent") <> " 30"
      assert default =~ " 10"
      assert %{n: nil, unit: "excluded on 3", sub: [_ | _]} = data(graph, "models").activity
      assert %{n: 25, unit: "ranked in Shadow"} = data(graph, "decision").activity
      assert %{n: 40, unit: "dispatched", sub: subs} = data(graph, "end").activity
      assert "fast 30" in subs and "failover 1" in subs

      # The numbers of the steps that became settings go on the settings.
      settings = Map.new(RoutingFlow.settings(draft, facts(draft), activity), &{&1.id, &1})
      assert %{n: 12, unit: "chosen by a session pin"} = settings["pin"].activity
      assert %{n: 4, unit: "lifted to the requested class"} = settings["tier"].activity
      assert %{n: 2, unit: "cooling down after failures"} = settings["cooldowns"].activity
      assert settings["cooldowns"].value == "None now"
      refute settings["cooldowns"].warn
    end

    test "a week with no requests is no data, never a zero" do
      draft = draft()

      graph =
        RoutingFlow.graph(draft, facts(draft),
          activity: %{pipeline: week(%{requests: 0}), tasks: nil, saved: draft, saved_tasks: []}
        )

      assert %{n: nil, unit: "No requests in the last seven days"} =
               data(graph, "start").activity

      for id <- ~w(models decision end), do: assert(is_nil(data(graph, id).activity), id)

      saved = saved_tasks(["ui"])

      graph =
        RoutingFlow.graph(saved, facts(saved),
          activity: activity(saved, %{tasks_week() | decisions: 0, lanes: %{}, fell_back: 0})
        )

      assert %{n: nil, unit: "No decisions in the last seven days"} =
               data(graph, "lane-0").activity

      assert is_nil(data(graph, "lane-otherwise").activity)
    end

    test "each branch takes its own label's counts, Otherwise the fallbacks" do
      saved = saved_tasks(["ui", "review", "docs"])
      graph = RoutingFlow.graph(saved, facts(saved), activity: activity(saved, tasks_week()))

      assert %{n: 20, unit: "labelled", sub: ["header 12", "judged 8"]} =
               data(graph, "lane-0").activity

      assert %{n: 5, sub: ["carried 5"]} = data(graph, "lane-1").activity
      # Saved, and the week recorded decisions: none labelled it is a count.
      assert %{n: 0, unit: "labelled", sub: []} = data(graph, "lane-2").activity

      assert %{n: 15, unit: "fell back", sub: ["no label 10", "low confidence 4"]} =
               data(graph, "lane-otherwise").activity

      assert %{n: 40, unit: "decisions", sub: ["Shadow 40"]} = data(graph, "decision").activity
    end

    test "a branch new in the draft has no data yet; a renamed one inherits nothing" do
      saved = saved_tasks(["ui", "review"])

      # The draft renames `ui` to `screens`, keeps `review` and adds `docs`
      # before it: branches are matched by name, never by position.
      draft = saved_tasks(["screens", "docs", "review"])
      graph = RoutingFlow.graph(draft, facts(draft), activity: activity(saved, tasks_week()))

      new = %{n: nil, unit: "No data yet: new in this draft", sub: []}
      assert data(graph, "lane-0").activity == new
      assert data(graph, "lane-1").activity == new
      assert %{n: 5, sub: ["carried 5"]} = data(graph, "lane-2").activity

      # The recorded label the draft no longer has is named on the classification.
      assert %{sub: ["Shadow 40", "Not in this draft: ui 20"]} =
               data(graph, "decision").activity

      # A draft branch named like a recorded label takes that label's counts.
      back = saved_tasks(["review", "ui"])
      graph = RoutingFlow.graph(back, facts(back), activity: activity(saved, tasks_week()))
      assert %{n: 20} = data(graph, "lane-1").activity
    end

    test "while the branches are read, and when the saved profile is not Task intent" do
      saved = saved_tasks(["ui"])
      graph = RoutingFlow.graph(saved, facts(saved), activity: activity(saved, :loading))

      reading = %{n: nil, unit: "Reading the last seven days…", sub: []}
      assert data(graph, "lane-0").activity == reading
      assert data(graph, "lane-otherwise").activity == reading
      assert data(graph, "decision").activity == reading
      # Start comes from what the editor already read.
      assert %{n: 40} = data(graph, "start").activity

      graph = RoutingFlow.graph(saved, facts(saved), activity: activity(saved, :failed))
      assert %{unit: "The last seven days could not be read"} = data(graph, "decision").activity

      # Saved as Declared, drafted as Task intent: nothing recorded is a branch's.
      declared = draft()

      graph =
        RoutingFlow.graph(saved, facts(saved),
          activity: %{pipeline: week(), tasks: nil, saved: declared, saved_tasks: []}
        )

      assert %{unit: "No data yet: new in this draft"} = data(graph, "lane-0").activity
      assert is_nil(data(graph, "decision").activity)
    end

    test "a branch's activity line is counted in its height, so branches do not overlap" do
      saved = saved_tasks(["ui", "review", "docs"])
      bare = RoutingFlow.graph(saved, facts(saved))
      shown = RoutingFlow.graph(saved, facts(saved), activity: activity(saved, tasks_week()))

      span = fn graph -> at(graph, "lane-otherwise").y - at(graph, "lane-0").y end
      assert span.(shown) > span.(bare)

      lanes =
        shown |> Graph.nodes() |> Enum.filter(&(&1.type == "lane")) |> Enum.sort_by(& &1.y)

      for [upper, lower] <- Enum.chunk_every(lanes, 2, 1, :discard) do
        assert lower.y >= upper.y + RoutingFlow.node_height(upper),
               "#{upper.id} and #{lower.id} overlap"
      end
    end
  end
end
