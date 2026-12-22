defmodule IxwayWeb.Configure.RoutingProfiles do
  @moduledoc """
  Gateway › Routing › Profiles: the list of routing profiles, and the
  editor for one (ADR-0249 decisions 2 to 4).

  ## Opening is an address, editing is a draft

  Which profile is open is the page's address (`?profile=<name>`, or
  `?profile=new`), so opening and closing one is a patch any reader may
  make, with or without a recent sign-in. So is how it is shown:
  `&view=flow` adds the flow (`IxwayWeb.RoutingFlowComponents`, ADR-0288)
  above the list editor, which stays the default; the choice is kept while
  the draft is edited. The flow's controls send the same events as the
  list's (`profile_change`, `profile_move`, `profile_task`). Every edit
  stages the whole
  profile in the page's draft as one `IxwayWeb.Configure.RoutingProfileChange`
  (`IxwayWeb.Configure.Review.stage_object/2`); the review bar counts it and
  Save writes it. The draft lives in the Configure LiveView, so moving to
  another tab keeps it, and coming back shows the profile as staged. A
  draft edited back to what is saved is unstaged.

  ## What the editor reads

  The strip reads recorded decisions (`Ixway.Observe.Routing.Pipeline`),
  once when a profile opens and after a save. The strategy cards and the
  model bands read live state through `Ixway.Routing.Readiness`, on every
  edit. Neither adds anything to the request path.

  The flow draws the strip's numbers on its nodes and settings, and for a saved Task
  intent profile its lanes' counts (`Pipeline.tasks/2`, ADR-0288 decision
  7). Those are read in the background (`start_async`) the first time the
  flow shows that profile, so the canvas is drawn without them and they
  fill in; they describe the saved profile, so an edit never reads them
  again. Activity is off until `&activity=on` is in the address.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [start_async: 3]

  alias Ixway.Gateway.ModelCatalog
  alias Ixway.Gateway.Routing.{Catalog, Classifier, Declared, Escalation, TaskIntent}
  alias Ixway.Intelligence.Connections
  alias Ixway.Observe.Routing
  alias Ixway.Observe.Routing.Pipeline
  alias Ixway.Operator.{GatewayConfig, GatewayEditor, RoutingChanges}
  alias Ixway.Routing.Intelligence.Config, as: JudgeConfig
  alias Ixway.Routing.Readiness
  alias IxwayWeb.Configure.{Review, RoutingFlowLayout, RoutingProfileChange}
  alias IxwayWeb.ProviderName

  @classes ~w(light standard frontier)
  # `Ixway.Gateway.Intent` owns these: they keep a profile's name from ever
  # being a model a provider serves. `claude-ixway-` is for a harness that
  # needs a `claude-` model name.
  @prefixes ["ixway/", "claude-ixway-"]
  # `Ixway.Gateway.Routing.TaskIntent` owns these too: the lane control
  # never offers more tasks than the strategy accepts.
  @max_tasks 16
  @max_lane 32
  @max_name 32
  @reserved_names ~w(unknown other)
  @events ~w(profile_delete profile_change profile_move profile_order profile_task profile_branch)
  @layout_events ~w(profile_layout_reset)
  @name_rule ~r/\A[a-z][a-z0-9_]{0,31}\z/
  @rule "A task name is lowercase letters, digits and _, starts with a letter " <>
          "and is at most #{@max_name} characters."

  @doc """
  The events the editor sends: each stages through the review draft, but
  `profile_branch`, which only opens a branch of the flow for editing, and
  `layout_events/0`, which only arrange the flow.
  """
  @spec events() :: [String.t()]
  def events, do: @events ++ @layout_events

  @doc """
  The flow's Reset layout: it forgets where this reader moved the open
  profile's nodes (`IxwayWeb.Configure.RoutingFlowLayout`), stages nothing,
  and any reader of the profile may send it.
  """
  @spec layout_events() :: [String.t()]
  def layout_events, do: @layout_events

  @doc "A profile that does not exist yet: Declared order, Shadow, pinned."
  @spec blank() :: map()
  defdelegate blank(), to: RoutingChanges, as: :blank_profile

  @doc """
  Reads the list, and the open profile's editor, for the Profiles tab. The
  open profile is `params["profile"]`.
  """
  @spec open(socket :: Phoenix.LiveView.Socket.t(), params :: map()) ::
          Phoenix.LiveView.Socket.t()
  def open(socket, params) do
    open =
      case params["profile"] do
        "new" -> :new
        name when is_binary(name) and name != "" -> name
        _none -> nil
      end

    socket
    |> assign(:profile_open, open)
    |> assign(:profile_view, if(params["view"] == "flow", do: "flow", else: "list"))
    |> assign(:profile_activity, params["activity"] == "on")
    |> then(&if(open == :new, do: &1, else: assign(&1, :profile_created, nil)))
    |> load()
  end

  @doc "Re-reads the Profiles tab, after a save or a change elsewhere."
  @spec load(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load(%{assigns: %{area: "routing", tab: "profiles"} = assigns} = socket) do
    profiles = GatewayConfig.editable()["intents"] || []
    enforced = for %{"mode" => "enforce", "name" => name} <- profiles, do: name

    outcomes =
      Pipeline.default_since()
      |> Routing.enforced_outcomes(enforced)
      |> Map.new(&{&1.intent, &1})

    rows = for profile <- profiles, do: %{profile: profile, last_week: outcomes[profile["name"]]}

    case created(assigns, profiles) do
      nil ->
        editor =
          assigns[:profile_open]
          |> editor(profiles, socket.assigns)
          |> keep_branch_state(assigns[:profile_editor])

        socket
        |> assign(:profile_list, rows)
        |> assign(:profile_editor, editor)
        |> task_activity()

      name ->
        socket
        |> RoutingFlowLayout.renamed(:new, name)
        |> assign(:profile_list, rows)
        |> assign(:profile_open, name)
        |> assign(:profile_created, nil)
        |> assign(:profile_editor, editor(name, profiles, socket.assigns))
        |> task_activity()
        |> Phoenix.LiveView.push_patch(
          to:
            IxwayWeb.Configure.tab_path("routing", "profiles",
              profile: name,
              view: if(assigns[:profile_view] == "flow", do: "flow"),
              activity: if(assigns[:profile_activity] == true, do: "on")
            )
        )
    end
  end

  def load(socket), do: socket

  # A saved Task intent profile shown as a flow, with its activity on, reads
  # its lanes' week once: the read is kept by profile name, so a patch of
  # the same profile (List and back, activity off and on) or an edit of its
  # draft does not read it again. Disconnected, nothing starts.
  defp task_activity(socket) do
    assigns = socket.assigns
    saved = saved_profile(assigns[:profile_editor])
    name = saved && saved["name"]

    wanted? =
      assigns[:profile_view] == "flow" and assigns[:profile_activity] != false and
        is_binary(name) and RoutingProfileChange.strategy_module(saved) == TaskIntent

    case assigns[:profile_task_week] do
      %{name: ^name} when wanted? ->
        socket

      _other when wanted? ->
        socket
        |> assign(:profile_task_week, %{name: name, tasks: :loading})
        |> start_async(:routing_flow_tasks, fn -> {name, Pipeline.tasks(name)} end)

      _other ->
        socket
    end
  end

  defp week_tasks(%{name: name, tasks: tasks}, name), do: tasks
  defp week_tasks(_week, _name), do: :loading

  defp saved_profile(%{saved: %{} = saved}), do: saved
  defp saved_profile(_editor), do: nil

  @doc "Takes a lane week when its background read finishes; one for another profile is dropped."
  @spec handle_async(result :: term(), socket :: Phoenix.LiveView.Socket.t()) ::
          Phoenix.LiveView.Socket.t()
  def handle_async(
        {:ok, {name, tasks}},
        %{assigns: %{profile_task_week: %{name: name}}} = socket
      ),
      do: assign(socket, :profile_task_week, %{name: name, tasks: tasks})

  def handle_async({:exit, _reason}, %{assigns: %{profile_task_week: %{} = week}} = socket),
    do: assign(socket, :profile_task_week, %{week | tasks: :failed})

  def handle_async(_stale, socket), do: socket

  @doc """
  What the flow draws as activity (`IxwayWeb.Configure.RoutingFlow.graph/3`'s
  `activity:`), or nil: activity off, or a profile not saved yet.
  """
  @spec flow_activity(assigns :: map()) :: map() | nil
  def flow_activity(assigns) do
    editor = assigns[:profile_editor]
    saved = saved_profile(editor)

    if assigns[:profile_activity] != false and is_map(saved) do
      name = saved["name"]

      tasks =
        if RoutingProfileChange.strategy_module(saved) == TaskIntent,
          do: week_tasks(assigns[:profile_task_week], name)

      %{
        pipeline: editor.pipeline,
        tasks: tasks,
        saved: saved,
        saved_tasks: for(%{"name" => task} <- tasks(saved), do: task)
      }
    end
  end

  # A new profile the review bar just saved: its draft is gone and a profile
  # by the name it staged now exists. The editor moves to it, so a later edit
  # is an edit of the saved profile rather than a second new one.
  defp created(%{profile_open: :new, profile_created: name} = assigns, profiles)
       when is_binary(name) do
    if is_nil(staged(assigns, :new)) and Enum.any?(profiles, &(&1["name"] == name)),
      do: name
  end

  defp created(_assigns, _profiles), do: nil

  @doc "Every model the catalogue serves, as the model picker offers it."
  @spec model_options() :: [{String.t(), String.t()}]
  def model_options do
    ModelCatalog.models_by_backend()
    |> Enum.flat_map(fn {model, backends} ->
      Enum.map(backends, &{"#{ProviderName.text(&1)} / #{model}", Jason.encode!([&1, model])})
    end)
    |> Enum.sort()
  end

  @doc "Private model choices offered only for a generative routing judge."
  @spec intelligence_models(Ixway.Accounts.Scope.t()) :: [{String.t(), String.t()}]
  def intelligence_models(scope) do
    if !Ixway.ManagedPolicy.managed?() && Ixway.Access.allowed?(scope, :configure_intelligence) do
      for {name, entry} <- Enum.sort(Connections.list()),
          selector = Connections.selector(name, entry),
          do: {"#{name} · #{entry["model"]}", selector}
    else
      []
    end
  end

  @doc "The configured System One judge connections, by name."
  @spec judge_names() :: [String.t()]
  def judge_names, do: JudgeConfig.profiles() |> Map.keys() |> Enum.sort()

  # ── The editor ────────────────────────────────────────────────────────

  # A re-read of the same profile (an address patch such as Show activity,
  # or a save elsewhere) keeps the open branch and the refused names while
  # the draft is the one they were kept against.
  defp keep_branch_state(%{open: open, draft: draft} = editor, %{open: open, draft: draft} = was),
    do: Map.merge(editor, Map.take(was, [:open_branch, :refusals]))

  defp keep_branch_state(editor, _was), do: editor

  defp editor(nil, _profiles, _assigns), do: nil

  defp editor(open, profiles, assigns) do
    saved = if open == :new, do: nil, else: Enum.find(profiles, &(&1["name"] == open))

    if open != :new and is_nil(saved) do
      %{missing: open}
    else
      draft = staged(assigns, open) || saved || blank()

      %{
        open: open,
        saved: saved,
        revision: GatewayEditor.profile_revision(saved),
        pipeline: saved && Pipeline.profile(saved["name"])
      }
      |> with_draft(draft)
    end
  end

  # Everything derived from the draft: the cards' readiness, the models'
  # facts, and the first reason the draft would be refused at save.
  defp with_draft(editor, draft) do
    module = RoutingProfileChange.strategy_module(draft) || Declared
    opts = get_in(draft, ["strategy", "opts"]) || %{}

    Map.merge(editor, %{
      draft: draft,
      module: module,
      opts: opts,
      readiness: Readiness.all(draft, %{module => opts}),
      targets: Readiness.targets(draft),
      problem: problem(editor, draft)
    })
  end

  defp problem(editor, draft) do
    change = %{
      "original" => editor.saved && editor.saved["name"],
      "profile" => draft,
      "expected" => editor.revision
    }

    case GatewayEditor.put_profile(GatewayConfig.editable(), change) do
      {:ok, _document} -> nil
      {:error, :stale_revision} -> nil
      {:error, message} -> message
    end
  rescue
    error in [ArgumentError, KeyError] -> Exception.message(error)
  end

  defp staged(assigns, open) do
    case Map.get(Review.draft(assigns), RoutingProfileChange.key(open)) do
      %{payload: %{profile: profile}} -> profile
      _none -> nil
    end
  end

  # ── Events ────────────────────────────────────────────────────────────

  @doc "Answers one of `events/0` for the open profile, after the frame admitted it."
  @spec handle_event(event :: String.t(), params :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  # Which flow branch is open for editing is the editor's own state, not
  # the draft's: `"task"` names the branch to open; `"close"` names the one
  # Done closes, and drops a refusal kept for it (a refused name keeps its
  # branch open until then).
  def handle_event("profile_delete", %{"name" => name, "revision" => revision}, socket) do
    case RoutingProfileChange.saved(name) do
      %{} = saved ->
        if GatewayEditor.profile_revision(saved) == revision do
          socket =
            Review.stage_object(socket, %{
              key: RoutingProfileChange.key(name),
              object: RoutingProfileChange,
              payload: %{delete: name},
              revision: revision
            })

          Review.handle_event("open_review", %{}, socket)
        else
          {:noreply,
           Phoenix.LiveView.put_flash(
             socket,
             :error,
             "This profile changed. Reload before deleting it."
           )}
        end

      nil ->
        {:noreply,
         Phoenix.LiveView.put_flash(
           socket,
           :error,
           "This profile no longer exists. Reload the page."
         )}
    end
  end

  def handle_event("profile_layout_reset", _params, socket),
    do: {:noreply, RoutingFlowLayout.reset(socket)}

  def handle_event(
        "profile_branch",
        params,
        %{assigns: %{profile_editor: %{draft: _draft} = editor}} = socket
      ) do
    closed =
      case Integer.parse(to_string(params["close"])) do
        {at, ""} -> [at]
        _none -> []
      end

    # Done closes its own branch only: a branch kept open by a refused name
    # closing must not close the one open now.
    was = editor[:open_branch]

    open =
      case {Integer.parse(to_string(params["task"])), closed} do
        {{at, ""}, _closed} when at >= 0 -> at
        {_none, [at]} when at != was -> was
        _close -> nil
      end

    refusals = Map.drop(Map.get(editor, :refusals, %{}), closed)

    {:noreply,
     assign(
       socket,
       :profile_editor,
       Map.merge(editor, %{open_branch: open, refusals: refusals})
     )}
  end

  def handle_event(
        event,
        params,
        %{assigns: %{profile_editor: %{draft: draft} = editor}} = socket
      ) do
    # A saved profile's name is its identity; only a new one names itself,
    # whole or as its prefix and the rest.
    params =
      if editor.saved,
        do:
          Map.update(
            params,
            "profile",
            %{},
            &Map.drop(&1, ~w(name name_prefix name_suffix))
          ),
        else: params

    edited = edit(event, params, draft)

    updated =
      socket
      |> stage(edited)
      |> put_refusals(name_checks(event, params, draft), draft, edited)
      |> put_open_branch(event, params, draft, edited)
      |> shift_layout(params, draft, edited)

    cond do
      event == "profile_change" && params["review"] == "true" && editor.open == :new &&
          is_nil(updated.assigns.profile_editor.problem) ->
        Review.handle_event("open_review", %{}, updated)

      params["v"] == 1 ->
        {:reply,
         if(edited != draft, do: %{ok: true}, else: %{error: "That move no longer applies."}),
         updated}

      true ->
        {:noreply, updated}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # A task name typed in either editor that cannot be used is refused, and
  # the reason is kept beside that task (or the flow's Add task) until the
  # name is typed again, or the task list changes under it.
  defp put_refusals(socket, {touched, found}, draft, edited) do
    editor = socket.assigns.profile_editor
    kept = Map.get(editor, :refusals, %{})

    kept =
      if length(tasks(draft)) == length(tasks(edited)) and
           RoutingProfileChange.strategy_module(draft) ==
             RoutingProfileChange.strategy_module(edited),
         do: kept,
         else: Map.take(kept, [:add])

    # Add task's reason is about the name typed there: once anything else
    # changes the draft (a rename that frees the name, a removal), it may no
    # longer be true, so it goes until a name is typed there again.
    kept = if edited != draft, do: Map.delete(kept, :add), else: kept

    refusals = kept |> Map.drop(touched) |> Map.merge(found)
    assign(socket, :profile_editor, Map.put(editor, :refusals, refusals))
  end

  # A branch added on the flow opens for editing; a branch removed closes,
  # and the open one keeps its place when one above it goes. A strategy
  # without tasks closes it.
  defp put_open_branch(socket, event, params, draft, edited) do
    editor = socket.assigns.profile_editor
    before = length(tasks(draft))
    now = length(tasks(edited))

    open =
      cond do
        RoutingProfileChange.strategy_module(edited) != TaskIntent -> nil
        event == "profile_task" and now == before + 1 -> now - 1
        now < before -> after_removal(editor[:open_branch], params["task"])
        true -> editor[:open_branch]
      end

    assign(socket, :profile_editor, Map.put(editor, :open_branch, open))
  end

  # A task removed moves the branches below it up one place in the task
  # list, so their nodes' ids change: each keeps where it was moved to.
  defp shift_layout(socket, params, draft, edited) do
    with true <- length(tasks(edited)) < length(tasks(draft)),
         {at, ""} <- Integer.parse(to_string(params["task"])) do
      RoutingFlowLayout.removed(socket, at)
    else
      false -> socket
      # Fewer tasks, not by one branch's Remove (the strategy changed):
      # a later branch must not open where an old one was moved.
      _whole -> RoutingFlowLayout.lanes_cleared(socket)
    end
  end

  defp after_removal(nil, _removed), do: nil

  defp after_removal(open, removed) do
    case Integer.parse(to_string(removed)) do
      {^open, ""} -> nil
      {at, ""} when at < open -> open - 1
      _below -> open
    end
  end

  # The task names an event types, by the key a refusal is kept under (the
  # task's position, or `:add`), and those that cannot be used.
  defp name_checks(event, params, draft) do
    tasks = tasks(draft)

    checks =
      if RoutingProfileChange.strategy_module(draft) == TaskIntent,
        do: typed_names(event, params),
        else: []

    found =
      for {key, typed} <- checks,
          {:error, message} <- [check_name(tasks, key, typed)],
          into: %{},
          do: {key, message}

    {Enum.map(checks, &elem(&1, 0)), found}
  end

  defp typed_names("profile_task", %{"op" => "rename", "task" => index, "name" => name})
       when is_binary(name) do
    case Integer.parse(to_string(index)) do
      {at, ""} -> [{at, name}]
      _invalid -> []
    end
  end

  defp typed_names("profile_task", %{"op" => "add", "name" => name}) when is_binary(name),
    do: [{:add, name}]

  defp typed_names("profile_change", %{"profile" => %{"tasks" => lanes}}) when is_map(lanes) do
    for {index, %{"name" => name}} when is_binary(name) <- lanes,
        {at, ""} <- [Integer.parse(index)],
        do: {at, name}
  end

  defp typed_names(_event, _params), do: []

  defp check_name(tasks, :add, typed), do: task_name(typed, Enum.map(tasks, & &1["name"]))

  defp check_name(tasks, at, typed) when at >= 0 and at < length(tasks),
    do: task_name(typed, tasks |> List.delete_at(at) |> Enum.map(& &1["name"]))

  defp check_name(_tasks, _at, _typed), do: {:ok, nil}

  defp edit("profile_change", %{"profile" => params}, draft), do: apply_form(draft, params)

  defp edit("profile_move", %{"target" => value, "direction" => direction}, draft) do
    targets = draft["targets"] || []
    index = Enum.find_index(targets, &(encode(&1) == value))
    offset = if direction == "up", do: -1, else: 1

    if is_integer(index) and (index + offset) in 0..(length(targets) - 1)//1 do
      other = Enum.at(targets, index + offset)

      moved =
        targets
        |> List.replace_at(index + offset, Enum.at(targets, index))
        |> List.replace_at(index, other)

      Map.put(draft, "targets", moved)
    else
      draft
    end
  end

  # A drag inside one quality-class band: the band's models take the
  # band's own slots in the new order, so models of other classes keep
  # their places. A drop into another band changes nothing here: a model's
  # class is changed in Model specs.
  defp edit("profile_order", %{"v" => 1, "parent" => class} = params, draft) do
    band =
      Readiness.targets(draft)
      |> Enum.filter(&(&1.class && Atom.to_string(&1.class) == class))
      |> Enum.map(&%{"backend" => &1.backend, "model" => &1.model})

    case move_targets(band, params) do
      {:ok, moved} -> Map.put(draft, "targets", into_slots(draft["targets"] || [], moved))
      _ -> draft
    end
  end

  defp edit("profile_task", %{"v" => 1, "parent" => task} = params, draft) when is_binary(task) do
    with {index, ""} when index >= 0 <- Integer.parse(task),
         lane when is_map(lane) <- Enum.at(tasks(draft), index),
         {:ok, moved} <- move_targets(lane["targets"] || [], params) do
      put_task_lanes(
        draft,
        &List.update_at(&1, index, fn lane -> Map.put(lane, "targets", moved) end)
      )
    else
      _ -> draft
    end
  end

  defp edit("profile_task", %{"op" => op} = params, draft) when is_binary(op),
    do: put_task_lanes(draft, &edit_tasks(&1, op, params, primary_targets(draft)))

  defp edit(_event, _params, draft), do: draft

  defp move_targets(targets, params) do
    items = Enum.map(targets, &%{id: encode(&1), target: &1})

    with {:ok, %{from: nil} = move} <- Narabe.Move.parse(params, :string),
         {:ok, ordered} <- Narabe.Move.apply(items, move) do
      {:ok, Enum.map(ordered, & &1.target)}
    else
      _ -> {:error, :invalid_move}
    end
  end

  # `moved` are some of `targets`, in a new order; they take the slots they
  # held, and every other target keeps its own.
  defp into_slots(targets, moved) do
    slots =
      targets
      |> Enum.with_index()
      |> Enum.filter(fn {target, _index} -> target in moved end)
      |> Enum.map(&elem(&1, 1))

    slots
    |> Enum.zip(moved)
    |> Enum.reduce(targets, fn {slot, target}, acc -> List.replace_at(acc, slot, target) end)
  end

  defp stage(socket, draft) do
    editor = socket.assigns.profile_editor
    key = RoutingProfileChange.key(editor.open)

    socket =
      if compact(draft) == compact(editor.saved || blank()),
        do: Review.unstage(socket, key),
        else:
          Review.stage_object(socket, %{
            key: key,
            object: RoutingProfileChange,
            payload: %{original: editor.saved && editor.saved["name"], profile: draft},
            revision: editor.revision
          })

    socket
    |> assign(:profile_editor, with_draft(editor, draft))
    |> assign(:profile_created, created_name(editor, draft))
  end

  # The name a new profile is staged under, when no profile has it yet: once
  # one does, the save made it.
  defp created_name(%{open: :new}, %{"name" => name}) when is_binary(name) and name != "" do
    taken? = Enum.any?(GatewayConfig.editable()["intents"] || [], &(&1["name"] == name))
    if taken?, do: nil, else: name
  end

  defp created_name(_editor, _draft), do: nil

  # A field the document stores as null and one the draft never set are the
  # same profile.
  defp compact(map) when is_map(map),
    do: for({k, v} <- map, not is_nil(v), into: %{}, do: {k, compact(v)})

  defp compact(list) when is_list(list), do: Enum.map(list, &compact/1)
  defp compact(value), do: value

  # ── The form ──────────────────────────────────────────────────────────

  @doc "The draft after one change of the editor's form."
  @spec apply_form(draft :: map(), params :: map()) :: map()
  def apply_form(draft, params) do
    draft
    |> put_name(params)
    |> put_text(params, "display_name")
    |> put_enum(params, "capability", @classes)
    |> put_enum(params, "mode", ~w(shadow enforce))
    |> put_enum(params, "placement", ~w(off shadow enforce))
    |> put_enum(params, "requested_tier", ~w(floor hint))
    |> put_boolean(params, "pin")
    |> put_location(params)
    |> put_latency(params)
    |> put_cost(params)
    |> put_targets(params)
    |> put_fallbacks(params)
    |> put_strategy(params)
    |> put_tasks(params)
  end

  # The editor posts the name as a fixed prefix and the rest; a whole name is
  # still accepted. A prefix typed into the rest is not doubled.
  defp put_name(draft, %{"name_suffix" => suffix} = params) when is_binary(suffix) do
    prefix = if params["name_prefix"] in @prefixes, do: params["name_prefix"], else: "ixway/"
    {_typed, rest} = split_name(String.trim(suffix))
    Map.put(draft, "name", if(rest == "", do: "", else: prefix <> rest))
  end

  defp put_name(draft, %{"name" => name}) when is_binary(name),
    do: Map.put(draft, "name", String.trim(name))

  defp put_name(draft, _params), do: draft

  @doc """
  A profile name as the editor shows it: the prefix the gateway requires
  (`ixway/` or `claude-ixway-`) and the rest. A name with neither keeps
  `ixway/` as its prefix and all of it as the rest.
  """
  @spec split_name(name :: String.t() | nil) :: {String.t(), String.t()}
  def split_name(nil), do: {"ixway/", ""}

  def split_name(name) do
    case Enum.find(@prefixes, &String.starts_with?(name, &1)) do
      nil ->
        {"ixway/", name}

      prefix ->
        {prefix, binary_part(name, byte_size(prefix), byte_size(name) - byte_size(prefix))}
    end
  end

  @doc "The prefixes a routing profile's name may start with."
  @spec prefixes() :: [String.t()]
  def prefixes, do: @prefixes

  defp put_text(draft, params, key) do
    case params do
      %{^key => value} when is_binary(value) ->
        case String.trim(value) do
          "" -> Map.put(draft, key, nil)
          text -> Map.put(draft, key, text)
        end

      _absent ->
        draft
    end
  end

  defp put_enum(draft, params, key, allowed) do
    case params do
      %{^key => value} when is_binary(value) ->
        if value in allowed, do: Map.put(draft, key, value), else: draft

      _absent ->
        draft
    end
  end

  defp put_boolean(draft, params, key) do
    case params do
      %{^key => value} when value in ["true", "false"] -> Map.put(draft, key, value == "true")
      _absent -> draft
    end
  end

  defp put_location(draft, %{"location" => "local_only"}),
    do: Map.merge(draft, %{"residency" => "local_only", "local_first" => false})

  defp put_location(draft, %{"location" => "prefer_local"}),
    do: Map.merge(draft, %{"residency" => "any", "local_first" => true})

  defp put_location(draft, %{"location" => "any"}),
    do: Map.merge(draft, %{"residency" => "any", "local_first" => false})

  defp put_location(draft, _params), do: draft

  defp put_latency(draft, %{"latency_kind" => "none"}), do: Map.put(draft, "latency", nil)

  defp put_latency(draft, %{"latency_kind" => kind}) when kind in ~w(interactive batch),
    do: Map.put(draft, "latency", kind)

  defp put_latency(draft, %{"latency_kind" => "ms"} = params) do
    case Integer.parse(to_string(params["latency_ms"] || "")) do
      {ms, ""} when ms > 0 -> Map.put(draft, "latency", ms)
      _blank_or_invalid -> Map.put(draft, "latency", 2_000)
    end
  end

  defp put_latency(draft, _params), do: draft

  defp put_cost(draft, %{"max_cost_per_mtok" => value}) when is_binary(value) do
    case String.trim(value) do
      "" -> Map.put(draft, "max_cost_per_mtok", nil)
      amount -> Map.put(draft, "max_cost_per_mtok", amount)
    end
  end

  defp put_cost(draft, _params), do: draft

  # The picker posts the chosen models in list order; the draft keeps its
  # reviewed order for the ones still chosen and appends the new ones.
  defp put_targets(draft, %{"targets_present" => _} = params) do
    chosen =
      params
      |> Map.get("targets", [])
      |> List.wrap()
      |> Enum.flat_map(&decode/1)
      |> Enum.uniq()

    kept = Enum.filter(draft["targets"] || [], &(&1 in chosen))
    Map.put(draft, "targets", kept ++ Enum.reject(chosen, &(&1 in kept)))
  end

  defp put_targets(draft, _params), do: draft

  defp put_fallbacks(draft, %{"fallbacks" => params}) when is_map(params) do
    fallbacks =
      Enum.reduce(~w(safety capacity), draft["fallbacks"] || %{}, fn trigger, acc ->
        put_fallback(acc, trigger, Map.fetch(params, trigger))
      end)

    if fallbacks == %{} and not Map.has_key?(draft, "fallbacks"),
      do: draft,
      else: Map.put(draft, "fallbacks", fallbacks)
  end

  defp put_fallbacks(draft, _params), do: draft

  defp put_fallback(acc, trigger, {:ok, ""}), do: Map.delete(acc, trigger)

  defp put_fallback(acc, trigger, {:ok, value}) do
    case decode(value) do
      [target] -> Map.put(acc, trigger, target)
      _ -> acc
    end
  end

  defp put_fallback(acc, _trigger, :error), do: acc

  defp put_strategy(draft, params) do
    current = RoutingProfileChange.strategy_module(draft) || Declared

    module =
      Enum.find(Catalog.strategies(), current, &(inspect(&1) == params["strategy"]))

    # A change of strategy starts from its defaults: the options the form
    # posted with it belong to the strategy it replaces.
    opts =
      if module == current,
        do: put_options(get_in(draft, ["strategy", "opts"]) || %{}, module, params["opts"]),
        else: Readiness.defaults(module)

    Map.put(draft, "strategy", %{"module" => inspect(module), "opts" => opts})
  end

  # Only the options the schema draws are read from the form; any other
  # option the document holds (a test client, a campaign stamp) is kept.
  defp put_options(opts, module, params) when is_map(params) do
    Enum.reduce(Catalog.options(module), opts, fn %{key: key, type: type}, acc ->
      name = Atom.to_string(key)

      case option_value(params, name, module) do
        {:ok, raw} -> put_option(acc, name, type, raw)
        :error -> acc
      end
    end)
  end

  defp put_options(opts, _module, _params), do: opts

  defp option_value(params, "model", module) when module in [Classifier, Escalation],
    do: IxwayWeb.Controls.submitted_value(%{control: :picker, other: :text}, params, "model")

  defp option_value(params, name, _module), do: Map.fetch(params, name)

  defp put_option(opts, name, type, raw) when is_binary(raw) do
    case {type, String.trim(raw)} do
      {_type, ""} -> Map.delete(opts, name)
      {{:number, _, _}, text} -> Map.put(opts, name, number(text, &Float.parse/1))
      {{:integer, _, _}, text} -> Map.put(opts, name, number(text, &Integer.parse/1))
      {_type, text} -> Map.put(opts, name, text)
    end
  end

  defp put_option(opts, _name, _type, _raw), do: opts

  # A value the browser let through but that is not a number stays as typed,
  # so the strategy's own validation names it.
  defp number(text, parse) do
    case parse.(text) do
      {value, ""} -> value
      _invalid -> text
    end
  end

  # ── Task lanes ────────────────────────────────────────────────────────

  @doc """
  One edit of a Task intent profile's task list (`tasks`, the strategy's
  one nested option), as the lane control (`IxwayWeb.RoutingSetupComponents.task_lanes/1`)
  sends it with the `profile_task` event. The server owns the order: every
  edit names a task by its position in the list, and an edit that does not
  fit the list changes nothing. Any front end can drive the same edits.

  `pool` is the profile's primary targets: a lane chooses only from them.
  A lane target outside the pool (the profile dropped the model) is kept,
  so the editor can say so, until it is removed.

    * `"add"` — a new task with no models (at most 16), named `task_<n>`,
      or with `"name"` the name typed, as `task_name/2` makes it; a name
      that cannot be used adds nothing.
    * `"add_subagent"` — the reserved `subagent` lane, when there is none.
    * `"remove"`, `"task"` — that task.
    * `"rename"`, `"task"`, `"name"` — the name typed, as `task_name/2`
      makes it; one that cannot be used changes nothing.
    * `"define"`, `"task"`, `"definition"` — trimmed; blank removes it.
    * `"targets"`, `"task"`, `"targets"` — the lane's chosen pool models, as
      `encode/1` values: kept ones keep their order, new ones go last.
    * `"add_target"`, `"task"`, `"target"` — one pool model, appended to the
      lane when it is not there yet and the lane has fewer than 32 (a
      palette drop on the flow). It names one model rather than the lane's
      whole choice, so it cannot undo another edit of the same lane.
    * `"remove_target"`, `"task"`, `"target"` — one model off the lane.
    * `"move"`, `"task"`, `"target"`, `"direction"` (`"up"` or `"down"`).
  """
  @spec edit_tasks(tasks :: [map()], op :: String.t(), params :: map(), pool :: [map()]) ::
          [map()]
  def edit_tasks(tasks, "add", params, _pool) do
    name =
      case params do
        %{"name" => typed} when is_binary(typed) ->
          task_name(typed, Enum.map(tasks, & &1["name"]))

        _none ->
          {:ok, next_task_name(tasks)}
      end

    case name do
      {:ok, name} when length(tasks) < @max_tasks ->
        tasks ++ [%{"name" => name, "targets" => []}]

      _full_or_refused ->
        tasks
    end
  end

  def edit_tasks(tasks, "add_subagent", _params, _pool) do
    if length(tasks) < @max_tasks and not Enum.any?(tasks, &(&1["name"] == TaskIntent.subagent())),
      do: tasks ++ [%{"name" => TaskIntent.subagent(), "targets" => []}],
      else: tasks
  end

  def edit_tasks(tasks, "rename", %{"task" => index, "name" => typed}, _pool)
      when is_binary(typed) do
    with {:ok, at} <- task_index(tasks, index),
         {:ok, name} <- task_name(typed, tasks |> List.delete_at(at) |> Enum.map(& &1["name"])) do
      List.update_at(tasks, at, &Map.put(&1, "name", name))
    else
      _refused -> tasks
    end
  end

  def edit_tasks(tasks, op, %{"task" => index} = params, pool) do
    with {:ok, at} <- task_index(tasks, index),
         task = Enum.at(tasks, at),
         {:ok, edited} <- edit_task(task, op, params, pool) do
      if edited == :removed,
        do: List.delete_at(tasks, at),
        else: List.replace_at(tasks, at, edited)
    else
      _no_change -> tasks
    end
  end

  def edit_tasks(tasks, _op, _params, _pool), do: tasks

  defp edit_task(_task, "remove", _params, _pool), do: {:ok, :removed}

  defp edit_task(task, "define", %{"definition" => text}, _pool) when is_binary(text) do
    case String.trim(text) do
      "" -> {:ok, Map.delete(task, "definition")}
      text -> {:ok, Map.put(task, "definition", text)}
    end
  end

  # The picker shows only the pool, so it governs only the pool's models; a
  # lane model outside it stays until it is removed by name.
  defp edit_task(task, "targets", params, pool) do
    chosen =
      params
      |> Map.get("targets", [])
      |> List.wrap()
      |> Enum.flat_map(&decode/1)
      |> Enum.filter(&(&1 in pool))
      |> Enum.uniq()

    lane = lane(task)
    kept = Enum.filter(lane, &(&1 in chosen or &1 not in pool))
    {:ok, Map.put(task, "targets", kept ++ Enum.reject(chosen, &(&1 in kept)))}
  end

  defp edit_task(task, "add_target", %{"target" => value}, pool) do
    lane = lane(task)

    case decode(value) do
      [target] ->
        if target in pool and target not in lane and length(lane) < @max_lane,
          do: {:ok, Map.put(task, "targets", lane ++ [target])},
          else: :unchanged

      [] ->
        :unchanged
    end
  end

  defp edit_task(task, "remove_target", %{"target" => value}, _pool) do
    {:ok, Map.put(task, "targets", Enum.reject(lane(task), &(encode(&1) == value)))}
  end

  defp edit_task(task, "move", %{"target" => value, "direction" => direction}, _pool)
       when direction in ["up", "down"] do
    lane = lane(task)
    index = Enum.find_index(lane, &(encode(&1) == value))
    offset = if direction == "up", do: -1, else: 1

    if is_integer(index) and (index + offset) in 0..(length(lane) - 1)//1,
      do: {:ok, Map.put(task, "targets", swap(lane, index, index + offset))},
      else: :unchanged
  end

  defp edit_task(_task, _op, _params, _pool), do: :unchanged

  defp task_index(tasks, index) when is_binary(index) do
    case Integer.parse(index) do
      {at, ""} -> task_index(tasks, at)
      _invalid -> :error
    end
  end

  defp task_index(tasks, at) when is_integer(at) and at >= 0 and at < length(tasks),
    do: {:ok, at}

  defp task_index(_tasks, _index), do: :error

  defp lane(task) do
    for %{"backend" => backend, "model" => model} <- List.wrap(task["targets"]),
        do: %{"backend" => backend, "model" => model}
  end

  defp swap(list, a, b) do
    list |> List.replace_at(a, Enum.at(list, b)) |> List.replace_at(b, Enum.at(list, a))
  end

  @doc """
  A task name as typed, made into the form the strategy accepts: trimmed
  and lowercased, accents dropped, each run of spaces and hyphens one `_`,
  any other character outside `a-z`, `0-9` and `_` dropped, repeated `_`
  made one, a leading and a trailing `_` dropped, and cut to 32
  characters. "UI work" is `ui_work`. It is what a client sends as
  `x-ixway-task`. A leading digit is kept ("2nd pass" is `2nd_pass`), so
  `task_name/2` can refuse it rather than drop it silently.
  """
  @spec normalize_task_name(typed :: String.t()) :: String.t()
  def normalize_task_name(typed) when is_binary(typed) do
    if(String.valid?(typed), do: typed, else: "")
    |> String.trim()
    |> String.downcase()
    |> String.normalize(:nfd)
    |> String.replace(~r/[\s\-]+/u, "_")
    |> String.replace(~r/[^a-z0-9_]/, "")
    |> String.replace(~r/_+/, "_")
    |> String.trim_leading("_")
    |> String.slice(0, @max_name)
    |> String.trim_trailing("_")
  end

  @doc """
  The name a task takes from what was typed (`normalize_task_name/1`), or
  why it cannot: nothing left once normalised, a name that starts with a
  digit, a reserved name, or the name of another task (`taken`). A name
  taken matches `^[a-z][a-z0-9_]{0,31}$`. The editors refuse such a name with this
  message rather than staging a task the strategy would refuse.
  """
  @spec task_name(typed :: String.t(), taken :: [String.t()]) ::
          {:ok, String.t()} | {:error, String.t()}
  def task_name(typed, taken) when is_binary(typed) do
    name = normalize_task_name(typed)
    subagent = TaskIntent.subagent()

    cond do
      name == "" ->
        {:error, "\"#{shorten(String.trim(typed))}\" has no letter to start a name. " <> @rule}

      not Regex.match?(@name_rule, name) ->
        {:error, "\"#{shorten(String.trim(typed))}\" starts with a digit. " <> @rule}

      name in @reserved_names ->
        {:error, "#{name} is reserved for requests with no known task. Choose another name."}

      name == subagent ->
        {:error, "subagent is the sub-agent branch's name. Add that branch with its own button."}

      name in taken ->
        {:error, "Another task is already named #{name}."}

      true ->
        {:ok, name}
    end
  end

  defp shorten(text) do
    if String.length(text) > 40, do: String.slice(text, 0, 39) <> "…", else: text
  end

  defp next_task_name(tasks) do
    names = MapSet.new(tasks, & &1["name"])

    1..(@max_tasks + 1)
    |> Enum.map(&"task_#{&1}")
    |> Enum.find(&(not MapSet.member?(names, &1)))
  end

  @doc "The draft's task list, as `edit_tasks/4` takes it: `[]` when it has none yet."
  @spec tasks(draft :: map()) :: [map()]
  def tasks(draft) do
    case get_in(draft, ["strategy", "opts", "tasks"]) do
      tasks when is_list(tasks) -> Enum.filter(tasks, &is_map/1)
      _none -> []
    end
  end

  @doc "The models a lane may choose from: the profile's targets that are not fallback reserves."
  @spec primary_targets(draft :: map()) :: [map()]
  def primary_targets(draft) do
    reserves = Map.values(draft["fallbacks"] || %{})

    for %{"backend" => backend, "model" => model} <- List.wrap(draft["targets"]),
        target = %{"backend" => backend, "model" => model},
        target not in reserves,
        do: target
  end

  # Only a Task intent draft has lanes; an empty list is no option at all,
  # so the profile reads as needing its tasks rather than as malformed.
  defp put_task_lanes(draft, edit) do
    if RoutingProfileChange.strategy_module(draft) == TaskIntent do
      case edit.(tasks(draft)) do
        [] -> update_in(draft, ["strategy", "opts"], &Map.delete(&1 || %{}, "tasks"))
        tasks -> put_in(draft, ["strategy", "opts", "tasks"], tasks)
      end
    else
      draft
    end
  end

  # The form posts each lane's name, definition and chosen models under
  # `profile[tasks][<position>]`; each becomes the edit the event would be.
  defp put_tasks(draft, %{"tasks" => lanes}) when is_map(lanes) do
    pool = primary_targets(draft)

    Enum.reduce(lanes, draft, fn {index, fields}, draft ->
      put_task_lanes(draft, fn tasks -> lane_fields(tasks, index, fields, pool) end)
    end)
  end

  defp put_tasks(draft, _params), do: draft

  defp lane_fields(tasks, index, fields, pool) when is_map(fields) do
    [
      is_binary(fields["name"]) && {"rename", %{"name" => fields["name"]}},
      is_binary(fields["definition"]) && {"define", %{"definition" => fields["definition"]}},
      Map.has_key?(fields, "present") && {"targets", %{"targets" => fields["targets"] || []}}
    ]
    |> Enum.filter(& &1)
    |> Enum.reduce(tasks, fn {op, params}, tasks ->
      edit_tasks(tasks, op, Map.put(params, "task", index), pool)
    end)
  end

  defp lane_fields(tasks, _index, _fields, _pool), do: tasks

  @doc "A model as the editor's controls post it: `[backend, model]` as JSON."
  @spec encode(target :: map()) :: String.t()
  def encode(%{"backend" => backend, "model" => model}), do: Jason.encode!([backend, model])

  defp decode(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, [backend, model]} when is_binary(backend) and is_binary(model) ->
        [%{"backend" => backend, "model" => model}]

      _invalid ->
        []
    end
  end

  defp decode(_value), do: []
end
