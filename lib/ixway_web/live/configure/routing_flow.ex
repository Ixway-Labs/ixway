defmodule IxwayWeb.Configure.RoutingFlow do
  @moduledoc """
  A routing profile's draft as a flow (ADR-0288): the route a request takes,
  and nothing else. A request enters by the profile's name (**Start**), the
  profile's **Models** are the pool, a **Decision** is made (Task intent's
  classification, or the strategy), Task intent fans out to one **branch**
  per task, the sub-agent branch and **Otherwise**, and the request is sent
  (**End**), with the **Fallback** models below it when any is configured.
  The profile's settings (mode, session pin, requested tier, minimum
  quality, limits, cooldowns) are not drawn as steps: `settings/3` lists
  them for the bar beside the canvas.

  The server owns the picture. `graph/3` is pure over the draft the profile
  editor holds and the model facts it already read
  (`Ixway.Routing.Readiness.targets/1`); positions are computed here, and
  everything a node shows is in its `data`, so the canvas
  (`IxwayWeb.RoutingFlowComponents.flow/1`) re-draws a node exactly when
  what it says changes. The canvas lets a person arrange it and nothing
  else (Hakushi's `readonly={:arrange}`): a node can be dragged to another
  place, but nothing connects, resizes or is deleted on it. Where someone
  put a node is a viewing preference, not the profile's: `positions:`
  carries it back here (`IxwayWeb.Configure.RoutingFlowLayout`), so every
  re-draw after an edit keeps it. A node's handles only anchor its edges
  (down the trunk of Start, Models and the Decision, then left to right,
  and from End down into Fallback); the canvas hides them and refuses a
  connection. With `editable: true`, a node's data carries what its own
  controls need (each model's `RoutingProfiles.encode/1` value, a task's
  position, the strategies to choose from), and those controls send the
  editor's own events, never Hakushi's.

  A node has no `width` or `height` here: its body's CSS gives the width
  (`node_width/1`), and Hakushi measures its height each time it is drawn,
  so a node that grows with an edit is not held at its first size. Nodes
  are placed from upper bounds of their heights (`node_height/1`, counting
  the lines a name, a model or a note wraps to, since nothing in a node is
  cut off), which also size the canvas (`height/1`). The canvas opens at
  100% and pans and zooms, so the columns are wide enough to read rather
  than squeezed to fit a window. An editable branch is collapsed to its
  name and models unless it is the one open (`open:`), so only one
  branch's fields take room.

  End runs the height of the branches and takes each one's edge on its own
  inlet, level with the branch's first line (`anchor/0`): the edges into
  End run straight across, one per branch. Once a branch or End has been
  moved, End takes them all on one handle.

  ## Activity (ADR-0288 decision 7)

  With `activity:`, the nodes also say what the SAVED profile did over the
  last seven days: Start, Models, the Decision and End carry the strip's
  numbers (`IxwayWeb.RoutingSetupComponents.pipeline_steps/2` over
  `Ixway.Observe.Routing.Pipeline.profile/2`, already read when the editor
  opened), the settings bar takes the pin, floor and cooldown numbers, and
  for Task intent the classification and each branch carry
  `Pipeline.tasks/2`'s counts: by mode, by recorded label and source, and
  the fallbacks by reason. A branch is matched by its name to the label
  recorded, never by position, so a branch new in the draft (or renamed)
  says it has no data yet rather than showing another's counts, and a
  recorded label the draft no longer has is named on the classification.
  Nothing recorded is "no data", never a zero. Counts only: nothing here
  says whether a label was right.

  The words are the editor's own: the strategy's label and summary
  (`IxwayWeb.RoutingStrategies`), the task lanes' refusal
  (`IxwayWeb.RoutingSetupComponents.lanes/3`), and the mode, pin and
  requested-tier wording of the list editor and the guide.
  """

  alias Ixway.Gateway.Routing.{Catalog, Declared, TaskIntent}
  alias IxwayWeb.Configure.{RoutingProfileChange, RoutingProfiles}

  alias IxwayWeb.{
    DurationText,
    Metric,
    ProviderName,
    RoutingSetupComponents,
    RoutingStrategies,
    RoutingVerdict
  }

  # Column widths and the gaps between them, in canvas pixels at 100%: also
  # the node bodies' CSS widths (`.ix-flow-node.is-*`). Start, Models and
  # the Decision are one trunk, then the branches, then End: 360 + 72 + 360
  # + 72 + 240. A column is wide enough for a model such as
  # `@cf/zai-org/glm-4.7-flash` on one line beside its rank and its
  # Earlier, Later and Remove buttons. The canvas pans and zooms, so the
  # picture is not squeezed to fit a window at 100%.
  @trunk_width 360
  @lane_width 360
  @end_width 240
  @gap 72
  @row_gap 48
  @lane_gap 24
  # A branch's edges meet it this far below its top, in the middle of its
  # first line (border 1, padding 12, half of the 28px head): so a branch's
  # edge into End runs straight across, however tall it is.
  @anchor 27

  # Drawn heights, in pixels, as the CSS sets them (bundle.css, RoutingFlow):
  # a node's padding and border (12 + 12 + 2), the 8px gap between its
  # lines, an eyebrow 16, a value or a name 20, a muted line 18, a hint 16,
  # a field, choice or button 30, a branch's first line 28 (its toggle), a
  # model row 24 at least. An activity line is 12px/16px under a 1px rule
  # and 6px of padding.
  @chrome 26
  @step 8
  @eyebrow 16
  @value 20
  @line 18
  @field 30
  @head 28
  @row 24
  @activity_line 16
  @activity_rule 7
  # A model row: its model's 13px mono lines (18), then its provider's 12px
  # lines (16), inside 2px of padding above and below.
  @chip_model_line 18
  @chip_note_line 16
  @chip_pad 4

  # Character advances, in pixels, for estimating how a text wraps: mono is
  # 0.6em; sans is a generous average, so a guess errs taller.
  @mono_13 7.8
  @mono_14 8.4
  @mono_15 9.0
  @sans_12 7.0
  @sans_13 7.4
  @sans_15 8.6
  # Content width: a node's width less its padding and border (30).
  @inner 30
  # A branch's toggle (Edit / Done, 52px) and its gap beside the name.
  @toggle 60
  # A model row's rank and its gap, and its Earlier/Later/Remove buttons
  # and their gap.
  @chip_rank 30
  @chip_moves 84
  # A refusal or problem line's rule and padding.
  @note_inset 10
  # Hakushi opens the canvas at 100% with the picture 40px in from its
  # top left corner; below it, room for its zoom controls (bottom left)
  # so they never sit on the lowest node.
  @margin 40
  @controls 64

  @step_nodes %{
    "named" => "start",
    "excluded" => "models",
    "strategy" => "decision",
    "floor" => "tier",
    "pin" => "pin",
    "dispatched" => "end"
  }
  @source_words %{
    "header" => "Header",
    "agent" => "Agent",
    "judge" => "Judged",
    "carried" => "Carried",
    "blocking" => "Blocking"
  }
  @activity_words %{
    "header" => "header",
    "agent" => "agent",
    "judge" => "judged",
    "carried" => "carried",
    "blocking" => "blocking"
  }

  @doc """
  The flow of `draft` (a profile as the editor stages it), with `targets`
  the facts of its models as `Ixway.Routing.Readiness.targets/1` gives them
  (`[]` draws each model by name alone).

  Options:

    * `editable: true` gives each node what its controls need to stage an
      edit; without it, nodes only show.
    * `open:` the position of the task branch being edited (an editable
      branch shows only its name and models until it is opened), or nil.
      A branch whose name was refused is open too, so its field and the
      reason show.
    * `readiness:` the editor's readiness per strategy module, for the
      strategy choice's words (`Ixway.Routing.Readiness.all/2`).
    * `catalogue:` `{label, value}` for every model the catalogue serves
      (`RoutingProfiles.model_options/0`), for adding one to the profile.
    * `new: true` for a profile not saved yet: Start then takes its name,
      when editable.
    * `refusals:` task names the editor refused, by task position or
      `:add` (`RoutingProfiles.task_name/2`'s messages).
    * `activity:` the saved profile's last seven days (see Activity above):
      `%{pipeline: summary, tasks: tasks, saved: profile, saved_tasks:
      names}` with `pipeline` `Pipeline.profile/2`'s summary or nil (a
      profile not saved), `tasks` `Pipeline.tasks/2`'s, `:loading` while it
      is read, `:failed`, or nil (the saved profile is not Task intent), and
      `saved_tasks` the saved profile's task names.
    * `positions:` `%{node_id => {x, y}}`, the places a person moved nodes
      to; every other node keeps its own place unless that would cover one
      of them.
  """
  @spec graph(draft :: map(), targets :: [map()], opts :: keyword()) :: Hakushi.Graph.t()
  def graph(draft, targets \\ [], opts \\ []) when is_map(draft) and is_list(targets) do
    module = RoutingProfileChange.strategy_module(draft) || Declared
    editable = Keyword.get(opts, :editable, false)
    activity = Keyword.get(opts, :activity)
    steps = step_activity(activity, draft)

    start =
      start(draft, editable and Keyword.get(opts, :new, false)) |> put_activity(steps["start"])

    models =
      models(draft, module, editable, Keyword.get(opts, :catalogue, []))
      |> put_activity(steps["models"])

    decision =
      decision(module, draft, editable, Keyword.get(opts, :readiness, %{}))
      |> put_activity(decision_activity(module, activity, draft, steps))

    branches = task_branches(module, draft, targets, editable, activity, opts)

    finish = finish(draft, module) |> put_activity(steps["end"])
    fallback = fallback(draft)

    {nodes, inlets} =
      place(
        [start, models, decision, branches, finish, fallback],
        positions(Keyword.get(opts, :positions))
      )

    lanes = for %{type: "lane", id: id} <- nodes, do: id
    inlet = Map.new(inlets, &{&1.lane, &1.id})

    edges =
      [edge("start", "models"), edge("models", "decision")] ++
        case lanes do
          [] ->
            [edge("decision", "end")]

          lanes ->
            for id <- lanes,
                pair <- [
                  edge("decision", id, path: "smooth"),
                  edge(id, "end", target_handle: inlet[id])
                ],
                do: pair
        end ++
        if(fallback, do: [edge("end", "fallback", path: "smooth", marker: "dot")], else: [])

    Hakushi.Graph.new(nodes: nodes, edges: edges)
  end

  defp task_branches(TaskIntent, draft, targets, editable, activity, opts) do
    branches(
      draft,
      targets,
      editable,
      activity,
      Keyword.get(opts, :refusals, %{}),
      Keyword.get(opts, :open)
    )
  end

  defp task_branches(_module, _draft, _targets, _editable, _activity, _opts), do: []

  @doc "How far below a branch's top its edges meet it, in pixels: the middle of its first line."
  @spec anchor() :: pos_integer()
  def anchor, do: @anchor

  @doc """
  The canvas height, in pixels, that shows the whole of `graph` at 100%:
  from its highest node to the bottom of its lowest (by `node_height/1`),
  with the 40px Hakushi opens the picture at from the canvas's top, and
  below it the margin and room for the canvas's zoom controls. The canvas
  is capped below it by the window (CSS).
  """
  @spec height(graph :: Hakushi.Graph.t()) :: pos_integer()
  def height(graph) do
    nodes = Hakushi.Graph.nodes(graph)
    top = nodes |> Enum.map(& &1.y) |> Enum.min(fn -> 0 end) |> min(0)
    bottom = nodes |> Enum.map(&(&1.y + node_height(&1))) |> Enum.max(fn -> 0 end)
    max(round(bottom - top) + 2 * @margin + @controls, 384)
  end

  @doc "The width a node of `type` is drawn at, in pixels: its body's CSS width."
  @spec node_width(type :: String.t()) :: pos_integer()
  def node_width(type) when type in ["lane", "add"], do: @lane_width
  def node_width(type) when type in ["end", "fallback"], do: @end_width
  def node_width(_type), do: @trunk_width

  # ── Placement ─────────────────────────────────────────────────────────

  # Three columns: a trunk of Start over Models over the Decision, the
  # branches (Task intent only), and End with Fallback under it. The
  # Decision is centred on the branches' column where the trunk above it
  # allows, so the fan-out is balanced. End runs the height of the branches,
  # from the first to Otherwise, and takes each branch's edge on its own
  # inlet level with that branch's first line: the edges into End run
  # straight across, one per branch, never along one another.
  #
  # A node the person moved (`positions`, a viewing preference kept per
  # profile: `IxwayWeb.Configure.RoutingFlowLayout`) stays where they put
  # it. Every other node keeps its own place unless that would cover a
  # moved one, and is then put below it (`settle/2`), so a branch just
  # added never lands on a node someone placed there. Once a branch or End
  # is moved, the branches no longer line up with End's inlets, so End is
  # its own height and takes every branch's edge on one handle.
  defp place([start, models, decision, branches, finish, fallback], positions) do
    branch_x = @trunk_width + @gap
    end_x = if branches == [], do: branch_x, else: branch_x + @lane_width + @gap

    {branches, span} =
      Enum.map_reduce(branches, 0, fn node, y ->
        {%{node | x: branch_x, y: y}, y + node_height(node) + @lane_gap}
      end)

    middle = div(max(span - @lane_gap, 0), 2)
    above = node_height(start) + @row_gap + node_height(models) + @row_gap
    decision = %{decision | x: 0, y: max(middle - div(node_height(decision), 2), above)}
    models = %{models | x: 0, y: decision.y - @row_gap - node_height(models)}
    start = %{start | x: 0, y: models.y - @row_gap - node_height(start)}

    finish =
      case branches do
        [] ->
          centre = decision.y + div(node_height(decision), 2)
          %{finish | x: end_x, y: centre - div(node_height(finish), 2)}

        [_first | _more] ->
          %{finish | x: end_x, y: 0}
      end

    fallback =
      fallback && %{fallback | x: end_x, y: finish.y + node_height(finish) + @row_gap}

    nodes =
      [start, models, decision | branches]
      |> Kernel.++([finish, fallback])
      |> Enum.reject(&is_nil/1)
      |> settle(positions)

    inlets(nodes, positions)
  end

  # End's inlets, one per branch level with its first line, while neither a
  # branch nor End has been moved (nor End pushed below a branch's top);
  # End then runs the height of the branches, unless that would cover a
  # node someone moved there. Otherwise none: one handle takes every
  # branch's edge.
  defp inlets(nodes, positions) do
    lanes = for %{type: "lane"} = lane <- nodes, do: lane
    finish = Enum.find(nodes, &(&1.id == "end"))

    inlets =
      for %{id: id, y: y} <- lanes, do: %{lane: id, id: "in-#{id}", top: y - finish.y + @anchor}

    if lanes != [] and level?(lanes, inlets, positions) do
      tall = tall_end(finish, inlets)

      if Enum.any?(nodes, &(Map.has_key?(positions, &1.id) and overlap?(rect(tall), rect(&1)))),
        do: {nodes, []},
        else: {hang(nodes, tall, positions), inlets}
    else
      {nodes, []}
    end
  end

  # No branch nor End moved, and End not pushed below the first branch.
  defp level?(lanes, inlets, positions) do
    not (Map.has_key?(positions, "end") or Enum.any?(lanes, &Map.has_key?(positions, &1.id)) or
           Enum.any?(inlets, &(&1.top < @anchor)))
  end

  defp tall_end(finish, inlets) do
    min_height = List.last(inlets).top + @anchor
    %{finish | data: %{finish.data | inlets: inlets, min_height: min_height}}
  end

  # End as tall as the branches, and Fallback (unless moved) hung under it.
  defp hang(nodes, finish, positions) do
    below = finish.y + node_height(finish) + @row_gap

    Enum.map(nodes, fn
      %{id: "end"} ->
        finish

      %{id: "fallback"} = fallback when not is_map_key(positions, "fallback") ->
        %{fallback | y: max(fallback.y, below)}

      node ->
        node
    end)
  end

  # The person's places first; then each other node, top to bottom, at its
  # own place, or pushed below whatever already placed it would cover.
  defp settle(nodes, positions) when map_size(positions) == 0, do: nodes

  defp settle(nodes, positions) do
    moved = for %{id: id} = node <- nodes, {x, y} <- [positions[id]], do: %{node | x: x, y: y}
    rest = nodes |> Enum.reject(&Map.has_key?(positions, &1.id)) |> Enum.sort_by(&{&1.y, &1.x})

    {placed, _rects} =
      Enum.reduce(rest, {moved, Enum.map(moved, &rect/1)}, fn node, {placed, rects} ->
        node = clear(node, rects, length(rects))
        {[node | placed], [rect(node) | rects]}
      end)

    by_id = Map.new(placed, &{&1.id, &1})
    Enum.map(nodes, &by_id[&1.id])
  end

  # Below every placed rectangle the node would cover, a gap apart.
  defp clear(node, _rects, 0), do: node

  defp clear(node, rects, tries) do
    case Enum.find(rects, &overlap?(rect(node), &1)) do
      nil -> node
      {_x, _y, _w, bottom} -> clear(%{node | y: bottom + @lane_gap}, rects, tries - 1)
    end
  end

  defp rect(node),
    do: {node.x, node.y, node.x + node_width(node.type), node.y + node_height(node)}

  # Closer than 8px counts as covering; a node put below one keeps the
  # column's own gap.
  defp overlap?({ax, ay, ar, ab}, {bx, by, br, bb}),
    do: ax < br + 8 and bx < ar + 8 and ay < bb + 8 and by < ab + 8

  # The places the person gave nodes, as `%{id => {x, y}}`.
  defp positions(nil), do: %{}

  defp positions(positions) when is_map(positions) do
    for {id, {x, y}} <- positions,
        is_binary(id),
        is_number(x),
        is_number(y),
        into: %{},
        do: {id, {x, y}}
  end

  @doc false
  # An upper bound of a node's drawn height, from what its data shows.
  @spec node_height(node :: map()) :: non_neg_integer()
  def node_height(%{type: "end", data: data} = node) do
    max(
      @chrome + body_height("end", data) + activity_height(data[:activity], node),
      data.min_height || 0
    )
  end

  def node_height(%{type: type, data: data} = node),
    do: @chrome + body_height(type, data) + activity_height(data[:activity], node)

  # Start's name wraps (15px mono); a new profile's is typed after its
  # prefix in a field that wraps (13px mono).
  defp body_height("start", data) do
    name =
      if data.naming do
        width = @trunk_width - @inner - prefix_width(data.prefix) - 4 - 18
        field_height(text_lines([{data.rest, @mono_13}], width))
      else
        char = if data.mono, do: @mono_15, else: @sans_15
        text_lines([{data.name, char}], @trunk_width - @inner) * @value
      end

    listed = if data.listed, do: @step + lines_height(data.listed, @trunk_width), else: 0
    @eyebrow + @step + name + listed
  end

  defp body_height("models", data) do
    width = chip_width(@trunk_width, data.editable)

    rows =
      Enum.map(data.rows, fn row ->
        chip_height(
          row.model,
          [row.provider || row.backend, row.reserve && "· fallback"],
          nil,
          width
        )
      end)

    add = if data.editable and data.add != [], do: @step + @field, else: 0
    @eyebrow + @step + rows_height(rows) + add
  end

  # The choice (or the strategy's name), the chosen strategy's status when
  # it has one, then its summary or the label sources, whole.
  defp body_height("decision", data) do
    choice =
      if data.editable,
        do: @field,
        else: text_lines([{data.value, @sans_15}], @trunk_width - @inner) * @value

    status = if data[:status], do: @step + @line, else: 0
    summary = if data[:summary], do: @step + lines_height(data.summary, @trunk_width), else: 0

    sources =
      if data[:sources],
        do: @step + lines_height("Task from: " <> data.sources, @trunk_width),
        else: 0

    @eyebrow + @step + choice + status + summary + sources
  end

  # Otherwise is its first line alone, so its edges meet it level.
  defp body_height("lane", %{kind: :otherwise}), do: @head

  # A branch reads its name, then its models in order. Opened for editing,
  # its first line is "Edit task" and Done, then its name and definition
  # fields (the definition wraps), then its Add model choice and Remove.
  defp body_height("lane", data) do
    lane_head(data) + lane_fields(data) +
      if(data.editable and data.open, do: @step + @field, else: 0) +
      notes([data.refused, data.problem]) + @step + lane_chips(data)
  end

  # Add task: its name and button, a refusal, then Add sub-agent branch.
  defp body_height("add", data) do
    @field + notes([data.refused]) + if(data.subagent, do: 0, else: @step + @field)
  end

  # End's value and line wrap at its width.
  defp body_height("end", data) do
    @eyebrow + @step + text_lines([{data.value, @sans_15}], @end_width - @inner) * @value + @step +
      lines_height(data.line, @end_width)
  end

  defp body_height("fallback", data) do
    @eyebrow + @step + text_lines([{data.value, @sans_15}], @end_width - @inner) * @value +
      Enum.sum(Enum.map(data.lines, &(@step + lines_height(&1, @end_width))))
  end

  # A branch's first line: "Edit task" and Done when open, else its name
  # (beside its toggle when editable), wrapped.
  defp lane_head(%{editable: true, open: true}), do: @head

  defp lane_head(%{editable: true} = data),
    do: max(@head, name_lines(data, @lane_width - @inner - @toggle) * @value)

  defp lane_head(data), do: max(@head, name_lines(data, @lane_width - @inner) * @value)

  # An open task's name and definition fields; the sub-agent branch's line
  # (open, or read-only); a read-only task's definition, whole.
  defp lane_fields(%{editable: true, open: true, kind: :task} = data) do
    definition = text_lines([{data.definition || "", @sans_13}], @lane_width - @inner - 18)
    @step + @field + @step + field_height(definition)
  end

  defp lane_fields(%{kind: :subagent, editable: editable, open: open})
       when open or not editable,
       do: @step + @line

  defp lane_fields(%{editable: false, definition: definition}) when is_binary(definition),
    do: @step + lines_height(definition, @lane_width)

  defp lane_fields(_data), do: 0

  defp lane_chips(%{chips: []}), do: @line

  defp lane_chips(data) do
    width = chip_width(@lane_width, data.editable)

    data.chips
    |> Enum.map(&chip_height(&1.model, [&1.provider || &1.backend], &1.warn, width))
    |> rows_height()
  end

  # A refusal or a problem, whole: 13px lines inside its rule and padding.
  defp notes(notes) do
    for note <- notes, note, reduce: 0 do
      height ->
        height + @step +
          text_lines([{note, @sans_13}], @lane_width - @inner - @note_inset) * @line
    end
  end

  defp activity_height(nil, _node), do: 0

  defp activity_height(activity, node) do
    width = node_width(node.type) - @inner

    @step + @activity_rule +
      text_lines([{activity_text(activity), @sans_12}], width) * @activity_line
  end

  # A branch's name: a task's in 14px mono, broken anywhere; the sub-agent
  # branch's title in 15px sans.
  defp name_lines(%{kind: :task, name: name}, width), do: text_lines([{name, @mono_14}], width)
  defp name_lines(data, width), do: text_lines([{data.label, @sans_15}], width)

  # The width a model row's words have: the column's content, less the
  # rank, and less the row's buttons when it has them.
  defp chip_width(node_width, editable),
    do: node_width - @inner - @chip_rank - if(editable, do: @chip_moves, else: 0)

  # A model row: its model (13px mono, broken at a hyphen or anywhere) on
  # as many lines as it takes, its provider (and any tag) under it in 12px,
  # and a warning under that.
  defp chip_height(model, notes, warn, width) do
    notes = notes |> Enum.reject(&(&1 in [nil, false, ""])) |> Enum.join(" ")
    model = text_lines([{model, @mono_13}], width) * @chip_model_line
    note = if notes == "", do: 0, else: text_lines([{notes, @sans_12}], width) * @chip_note_line
    warned = if warn, do: text_lines([{warn, @sans_12}], width) * @chip_note_line, else: 0
    max(@row, @chip_pad + model + note + warned)
  end

  defp rows_height([]), do: @line
  defp rows_height(rows), do: Enum.sum(rows) + (length(rows) - 1) * 4

  # Muted 13px lines at a node's width.
  defp lines_height(text, node_width),
    do: text_lines([{text, @sans_13}], node_width - @inner) * @line

  # A wrapping field: its lines of 18px, its padding and border.
  defp field_height(lines), do: max(@field, lines * @line + 12)

  defp prefix_width(prefix), do: String.length(prefix || "") * @mono_13 + 2

  @doc false
  # How many lines `parts` (each a text and its character advance, in
  # pixels) wrap to at `width`, as the browser breaks them: at spaces, after
  # a hyphen or a slash, and a piece wider than a line anywhere
  # (`overflow-wrap: anywhere`). An upper bound for the advances given.
  @spec text_lines(parts :: [{String.t(), number()}], width :: number()) :: pos_integer()
  def text_lines(parts, width) do
    parts
    |> Enum.flat_map(fn {text, char} ->
      for word <- String.split(text || "", ~r/\s+/, trim: true),
          {piece, at} <- word |> String.split(~r/(?<=[-\/])/, trim: true) |> Enum.with_index(),
          do: {String.length(piece), char, at > 0}
    end)
    |> Enum.reduce({1, 0.0}, &place_word(&1, &2, width))
    |> elem(0)
  end

  # One piece placed after `used` pixels of the current line: on it, on the
  # next line, or (wider than a line) broken across lines. A piece after a
  # hyphen joins its word without a space.
  defp place_word({chars, char, joined}, {lines, used}, width) do
    piece = chars * char
    gap = if used > 0 and not joined, do: char + 6, else: 0

    cond do
      used + gap + piece <= width -> {lines, used + gap + piece}
      used > 0 and piece <= width -> {lines + 1, piece}
      true -> break_word(chars, char, if(used > 0, do: lines + 1, else: lines), width)
    end
  end

  defp break_word(chars, char, lines, width) do
    per = max(trunc(width / char), 1)
    {lines + div(chars - 1, per), rem(chars - 1, per) * char + char}
  end

  # ── The route ─────────────────────────────────────────────────────────

  # A request enters by naming the profile. A new profile, for someone who
  # may edit it, is named here: its fixed prefix, then the rest typed.
  defp start(draft, naming) do
    name = draft["name"] || ""
    listed = draft["display_name"]
    {prefix, rest} = RoutingProfiles.split_name(if name == "", do: nil, else: name)

    node("start", "start", %{
      label: "Start",
      name: if(name == "", do: "New profile", else: name),
      mono: name != "",
      naming: naming,
      prefix: prefix,
      rest: rest,
      listed: if(listed in [nil, ""], do: nil, else: "Listed as #{listed}")
    })
  end

  # The pool every branch draws from, in declared order. A fallback-only
  # model is shown, marked, but is never dragged onto a branch: choosing a
  # reserve takes it out of the primary set.
  defp models(draft, module, editable, catalogue) do
    reserves = Map.values(draft["fallbacks"] || %{})
    chosen = Enum.map(draft["targets"] || [], &RoutingProfiles.encode/1)

    rows =
      for %{"backend" => backend, "model" => model} <- List.wrap(draft["targets"]) do
        target = %{"backend" => backend, "model" => model}
        value = RoutingProfiles.encode(target)

        %{
          value: value,
          label: "#{ProviderName.text(backend)} / #{model}",
          model: model,
          backend: backend,
          provider: ProviderName.label(backend),
          reserve: target in reserves,
          others: List.delete(chosen, value)
        }
      end

    node("models", "models", %{
      label: "Models",
      rows: rows,
      chosen: chosen,
      editable: editable,
      drag: editable and module == TaskIntent,
      add: if(editable, do: Enum.reject(catalogue, fn {_l, v} -> v in chosen end), else: [])
    })
  end

  defp decision(TaskIntent, draft, editable, readiness) do
    opts = get_in(draft, ["strategy", "opts"]) || %{}
    subagent = Enum.any?(RoutingProfiles.tasks(draft), &(&1["name"] == TaskIntent.subagent()))

    node("decision", "decision", %{
      label: "Classify task",
      strategy: inspect(TaskIntent),
      value: RoutingStrategies.label(TaskIntent),
      summary: nil,
      sources: sources(opts, subagent, draft["mode"]),
      editable: editable,
      choices: choices(editable, readiness),
      status: status(editable, readiness[TaskIntent])
    })
  end

  defp decision(module, _draft, editable, readiness) do
    node("decision", "decision", %{
      label: "Strategy",
      strategy: inspect(module),
      value: RoutingStrategies.label(module),
      summary: RoutingStrategies.summary(module),
      sources: nil,
      editable: editable,
      choices: choices(editable, readiness),
      status: status(editable, readiness[module])
    })
  end

  # The strategies, as the list's cards name them, with the cards' status
  # word where one is shown: `{label, value, name}`, the name alone for the
  # chosen one, whose status is a line under the choice (a closed choice
  # shows its whole name at the node's width).
  defp choices(false, _readiness), do: []

  defp choices(true, readiness) do
    for module <- Catalog.display_order() do
      label = RoutingStrategies.label(module)

      case status(true, readiness[module]) do
        nil -> {label, inspect(module), label}
        status -> {label <> " — " <> status, inspect(module), label}
      end
    end
  end

  defp status(true, %{status: status}) when status in [:limited, :cannot_decide],
    do: RoutingSetupComponents.status_text(status)

  defp status(_editable, _readiness), do: nil

  # The label sources the profile's options make possible, in precedence
  # order (`TaskIntent`'s moduledoc), as one line: the header always; the
  # agent signal only with a sub-agent branch; a judge's three only with a
  # judge and discovery on; blocking only when asked for, and only ever in
  # Enforced.
  defp sources(opts, subagent, mode) do
    judged = opts["judge"] not in [nil, ""] and opts["discovery"] != "off"
    blocking = judged and opts["discovery"] == "blocking"

    words =
      Enum.reject(
        [
          "header",
          subagent && "agent",
          judged && "judge",
          judged && "carried",
          blocking && "blocking"
        ],
        &(&1 in [nil, false])
      )
      |> Enum.map_join(" · ", &@source_words[&1])

    if blocking and mode != "enforce", do: words <> " (Enforced only)", else: words
  end

  defp branches(draft, targets, editable, activity, refusals, open) do
    opts = get_in(draft, ["strategy", "opts"]) || %{}
    judged = opts["judge"] not in [nil, ""]
    tasks = RoutingProfiles.tasks(draft)
    lanes = RoutingSetupComponents.lanes(tasks, targets, judged)
    pool = RoutingProfiles.primary_targets(draft)

    Enum.map(lanes, &lane(&1, pool, editable, judged, refusals, activity, open)) ++
      [otherwise(otherwise_activity(activity))] ++
      if(editable,
        do: [
          node("add-task", "add", %{
            label: "Add task",
            full: length(tasks) >= 16,
            subagent: Enum.any?(lanes, & &1.subagent),
            refused: refusals[:add]
          })
        ],
        else: []
      )
  end

  defp lane(lane, pool, editable, judged, refusals, activity, open) do
    in_lane = Enum.map(lane.rows, & &1.value)
    refused = refusals[lane.index]

    node("lane-#{lane.index}", "lane", %{
      label: if(lane.subagent, do: lane.title, else: "Task #{lane.name}"),
      kind: if(lane.subagent, do: :subagent, else: :task),
      index: lane.index,
      editable: editable,
      open: editable and (lane.index == open or refused != nil),
      judged: judged,
      name: lane.name,
      definition: lane.definition,
      problem: lane.problem,
      refused: refused,
      activity: lane_activity(activity, lane.name),
      add:
        if(editable,
          do:
            for(
              %{"backend" => backend, "model" => model} = target <- pool,
              value = RoutingProfiles.encode(target),
              value not in in_lane,
              do: {"#{ProviderName.text(backend)} / #{model}", value}
            ),
          else: []
        ),
      chips:
        for row <- lane.rows do
          [backend, model] = Jason.decode!(row.value)

          %{
            value: row.value,
            label: row.label,
            model: model,
            backend: backend,
            provider: row.provider_label,
            warn: if(row.in_pool, do: nil, else: "not a profile model")
          }
        end
    })
  end

  defp otherwise(activity) do
    node("lane-otherwise", "lane", %{
      label: "Otherwise",
      kind: :otherwise,
      index: nil,
      editable: false,
      open: false,
      line: "in declared order",
      chips: [],
      add: [],
      activity: activity
    })
  end

  # `inlets` and `min_height` are set where End is placed beside branches.
  defp finish(draft, _module) do
    node("end", "end", %{
      label: "End",
      value: "Sent to the first available model",
      line:
        if(draft["mode"] == "enforce",
          do: "In the decision's order",
          else: "Shadow: in declared order"
        ),
      inlets: [],
      min_height: nil
    })
  end

  defp fallback(draft) do
    lines =
      for {trigger, label} <- [{"safety", "Safety refusal"}, {"capacity", "Provider unavailable"}],
          %{"backend" => backend, "model" => model} <- [get_in(draft, ["fallbacks", trigger])],
          do: "#{label}: #{model_name(backend, model)}"

    if lines != [],
      do:
        node("fallback", "fallback", %{
          label: "Fallback",
          value: "On failure, tried once",
          lines: lines
        })
  end

  # ── Settings ──────────────────────────────────────────────────────────

  @doc """
  The profile's settings that are not steps of its route, as the bar beside
  the canvas shows them: each `%{id, label, value, href, warn, activity}`,
  in the list editor's words, with `href` the list control that edits it.
  A setting at a default that says nothing (Location: Any, no first-token
  target, no maximum cost, no display name, placement off, nothing cooling)
  is left out. The mode is not here: the bar edits it in place.

  With `activity:` (as `graph/3` takes it), the pin, the requested tier and
  cooldowns carry the strip's numbers.
  """
  @spec settings(draft :: map(), targets :: [map()], activity :: map() | nil) :: [map()]
  def settings(draft, targets, activity \\ nil) do
    module = RoutingProfileChange.strategy_module(draft) || Declared
    steps = step_activity(activity, draft)

    [
      setting("pin", "Session pin", pin(draft, module), "#profile_pin", steps["pin"]),
      setting("tier", "Requested tier", tier(draft), "#profile_requested_tier", steps["tier"]),
      setting("quality", "Minimum quality", quality(draft), "#routing-floor"),
      optional("location", "Location", location(draft), "#profile_location"),
      optional(
        "placement",
        "Replica placement",
        placement(draft["placement"]),
        "#profile_placement"
      ),
      optional(
        "latency",
        "First-token target",
        latency(draft["latency"]),
        "#profile_latency_kind"
      ),
      optional(
        "cost",
        "Maximum cost",
        cost(draft["max_cost_per_mtok"]),
        "#profile_max_cost_per_mtok"
      ),
      cooldowns(targets, steps["cooldowns"]),
      optional("listed", "Listed as", listed(draft["display_name"]), "#profile_display_name")
    ]
    |> Enum.filter(& &1)
  end

  defp tier(%{"requested_tier" => "hint"}), do: "Hint only"
  defp tier(_draft), do: "Minimum"

  defp quality(draft), do: String.capitalize(draft["capability"] || "standard")

  defp listed(name) when name in [nil, ""], do: nil
  defp listed(name), do: name

  # A setting at a default that says nothing has no chip.
  defp optional(_id, _label, nil, _href), do: nil
  defp optional(id, label, value, href), do: setting(id, label, value, href)

  # Cooldowns say something only while a model cools, or when the week
  # counted exclusions for one.
  defp cooldowns(targets, activity) do
    cooling = for %{cooling_ms: ms, model: model} <- targets, ms > 0, do: model
    counted = match?(%{n: n} when is_integer(n) and n > 0, activity)

    cond do
      cooling != [] ->
        %{
          setting(
            "cooldowns",
            "Cooldowns",
            "Cooling now: " <> Enum.join(cooling, ", "),
            "#routing-profile-models",
            activity
          )
          | warn: true
        }

      counted ->
        setting("cooldowns", "Cooldowns", "None now", "#routing-profile-models", activity)

      true ->
        nil
    end
  end

  defp setting(id, label, value, href, activity \\ nil),
    do: %{id: id, label: label, value: value, href: href, warn: false, activity: activity}

  defp pin(%{"pin" => false}, _module), do: "Off"

  defp pin(draft, TaskIntent) do
    if draft["mode"] == "enforce", do: "On, one per task", else: "On"
  end

  defp pin(_draft, _module), do: "On"

  # ── Shapes ────────────────────────────────────────────────────────────

  defp node(id, type, data) do
    %{id: id, type: type, x: 0, y: 0, data: Map.put_new(data, :activity, nil)}
  end

  defp edge(source, target, opts \\ []) do
    %{
      id: "#{source}->#{target}",
      source: source,
      target: target,
      target_handle: Keyword.get(opts, :target_handle),
      path: Keyword.get(opts, :path, "straight"),
      marker: Keyword.get(opts, :marker, "arrow")
    }
  end

  # ── Activity ──────────────────────────────────────────────────────────

  @doc """
  An activity's words after its number, as a node draws them on one line:
  its unit and then its parts, separated by middots.
  """
  @spec activity_text(activity :: map()) :: String.t()
  def activity_text(%{n: n, unit: unit, sub: sub}) do
    head = if is_integer(n), do: "#{n} #{unit}", else: unit
    Enum.join([head | sub], " · ")
  end

  defp put_activity(node, activity), do: put_in(node, [:data, :activity], activity)

  # The strip's numbers, by the node or setting they belong to. Nothing when
  # the profile is not saved, and only "no requests" when nothing was
  # recorded.
  defp step_activity(%{pipeline: %{requests: 0}}, _draft),
    do: %{"start" => activity(nil, "No requests in the last seven days")}

  # The steps are worded for the saved profile, which is what was recorded.
  defp step_activity(%{pipeline: %{} = summary} = activity, draft) do
    saved = activity[:saved] || draft
    steps = RoutingSetupComponents.pipeline_steps(summary, saved)

    cooling =
      Enum.find_value(summary.excluded.reasons, 0, fn
        {"cooldown", n} -> n
        _other -> nil
      end)

    steps
    |> Map.new(&{@step_nodes[&1.id], step(&1.id, &1)})
    |> Map.put("cooldowns", activity(cooling, RoutingVerdict.exclusion_reason("cooldown")))
  end

  defp step_activity(_activity, _draft), do: %{}

  defp step("named", step), do: activity(step.n, "requests", step.sub)
  defp step("dispatched", step), do: activity(step.n, "dispatched", step.sub)
  defp step("pin", step), do: activity(step.n, "chosen by a session pin")
  # Its number is the draft's models, not traffic: only its words are drawn.
  defp step("excluded", %{sub: [head | sub]}), do: activity(nil, head, sub)
  defp step(_id, %{n: n, sub: [head | sub]}), do: activity(n, head, sub)

  defp activity(n, unit, sub \\ []), do: %{n: n, unit: unit, sub: sub}

  defp decision_activity(TaskIntent, activity, draft, _steps),
    do: classify_activity(activity, Enum.map(RoutingProfiles.tasks(draft), & &1["name"]))

  defp decision_activity(_module, _activity, _draft, steps), do: steps["decision"]

  # A branch's recorded label, matched by name. A branch the saved profile
  # has no task for is new in the draft, so it has no data yet, whatever
  # its position; a saved one no request was labelled with is a counted
  # zero only when the window recorded decisions at all.
  defp lane_activity(%{tasks: %{decisions: 0}}, _name),
    do: activity(nil, "No decisions in the last seven days")

  defp lane_activity(%{tasks: %{lanes: lanes}} = activity, name) do
    case lanes do
      %{^name => %{requests: n, sources: sources}} ->
        activity(
          n,
          "labelled",
          for({source, count} <- sources, do: "#{source_word(source)} #{count}")
        )

      _none ->
        if name in (activity[:saved_tasks] || []),
          do: activity(0, "labelled"),
          else: activity(nil, "No data yet: new in this draft")
    end
  end

  defp lane_activity(%{tasks: :loading}, _name), do: activity(nil, "Reading the last seven days…")

  defp lane_activity(%{tasks: nil, pipeline: %{}}, _name),
    do: activity(nil, "No data yet: new in this draft")

  defp lane_activity(_activity, _name), do: nil

  defp otherwise_activity(%{tasks: %{decisions: n} = tasks}) when n > 0 do
    activity(
      tasks.fell_back,
      "fell back",
      for({reason, count} <- Enum.take(tasks.fallbacks, 2), do: fallback_words(reason, count))
    )
  end

  defp otherwise_activity(%{tasks: :loading}),
    do: activity(nil, "Reading the last seven days…")

  defp otherwise_activity(_activity), do: nil

  # The window's decisions by mode, and any recorded label the draft has
  # no branch for (one removed or renamed since).
  defp classify_activity(%{tasks: %{decisions: n} = tasks}, names) when n > 0 do
    modes =
      for {mode, label} <- [{"shadow", "Shadow"}, {"enforce", "Enforced"}],
          count = tasks.modes[mode],
          is_integer(count),
          do: "#{label} #{count}"

    gone =
      for {label, %{requests: count}} <- Enum.sort_by(tasks.lanes, &(-elem(&1, 1).requests)),
          label not in names,
          do: "#{label} #{count}"

    activity(
      n,
      "decisions",
      modes ++ if(gone == [], do: [], else: ["Not in this draft: " <> Enum.join(gone, ", ")])
    )
  end

  defp classify_activity(%{tasks: %{decisions: 0}}, _names),
    do: activity(nil, "No decisions in the last seven days")

  defp classify_activity(%{tasks: :failed}, _names),
    do: activity(nil, "The last seven days could not be read")

  defp classify_activity(%{tasks: :loading}, _names),
    do: activity(nil, "Reading the last seven days…")

  defp classify_activity(_activity, _names), do: nil

  defp source_word(source), do: Map.get(@activity_words, source, source)

  defp fallback_words(reason, count), do: "#{RoutingVerdict.fallback_reason(reason)} #{count}"

  # ── Words ─────────────────────────────────────────────────────────────

  defp location(%{"residency" => "local_only"}), do: "Local only"
  defp location(%{"local_first" => true}), do: "Prefer local"
  defp location(_draft), do: nil

  defp placement("shadow"), do: "Shadow"
  defp placement("enforce"), do: "Enforced"
  defp placement(_off), do: nil

  defp latency("interactive"), do: "Interactive"
  defp latency("batch"), do: "Batch"
  defp latency(ms) when is_number(ms), do: DurationText.format(ms)
  defp latency(_none), do: nil

  defp cost(value) when is_number(value), do: Metric.rate(value)
  defp cost(value) when is_binary(value) and value != "", do: Metric.rate(value)
  defp cost(_none), do: nil

  defp model_name(backend, model) do
    case ProviderName.label(backend) do
      nil -> "#{backend} / #{model}"
      label -> "#{label} / #{model}"
    end
  end
end
