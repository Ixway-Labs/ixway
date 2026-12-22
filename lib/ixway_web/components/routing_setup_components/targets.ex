defmodule IxwayWeb.RoutingSetupComponents.Targets do
  @moduledoc "Edits the models in a profile’s quality bands and ordered task lanes."

  use IxwayWeb, :html

  alias Ixway.Gateway.Routing.{Catalog, TaskIntent}
  alias IxwayWeb.Configure
  alias IxwayWeb.Configure.RoutingProfiles
  alias IxwayWeb.{DurationText, ProviderName}

  @classes [{"Light", "light"}, {"Standard", "standard"}, {"Frontier", "frontier"}]

  @doc "Quality classes in increasing capability order."
  @spec classes() :: [{String.t(), String.t()}]
  def classes, do: @classes

  # ── Quality-class bands ───────────────────────────────────────────────

  attr :targets, :list, required: true
  attr :draft, :map, required: true
  attr :module, :atom, required: true
  attr :opts, :map, required: true
  attr :models, :list, required: true
  attr :disabled, :boolean, required: true

  @doc "Groups models by quality class, with readiness, rank and routing roles."
  @spec class_bands(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def class_bands(assigns) do
    floor = assigns.draft["capability"] || "standard"
    rank = %{"light" => 0, "standard" => 1, "frontier" => 2}
    roles = roles(assigns.module, assigns.opts)
    flat = Enum.with_index(assigns.targets)

    bands =
      for {label, class} <- @classes do
        %{
          label: label,
          class: class,
          below: rank[class] < rank[floor],
          role: roles[class],
          chips: for({t, i} <- flat, t.class && Atom.to_string(t.class) == class, do: {t, i})
        }
      end

    assigns =
      assign(assigns,
        bands: bands,
        classes: @classes,
        unclassed: for({t, i} <- flat, is_nil(t.class), do: {t, i}),
        doms: dom_slugs(for({t, _i} <- flat, do: t.backend <> "-" <> t.model)),
        floor: floor,
        count: length(assigns.targets),
        chosen: Enum.map(assigns.draft["targets"] || [], &RoutingProfiles.encode/1)
      )

    ~H"""
    <section
      id="routing-profile-models"
      class="space-y-3 rounded-box border border-base-300 bg-base-100 p-4"
    >
      <div class="flex flex-wrap items-baseline justify-between gap-2">
        <h3 class="text-sm font-semibold">Models by Quality Class</h3>
        <span class="text-xs text-muted">
          Drag within a class, or use Earlier and Later. A model's class is set in its <.link
            id="routing-models-specs"
            navigate={Configure.area_path("providers")}
            class="link"
          >Model specs</.link>.
        </span>
      </div>
      <input type="hidden" name="profile[targets_present]" value="1" />
      <Controls.field_picker
        id="profile_targets"
        name="profile[targets]"
        value={@chosen}
        label="Models"
        options={@models}
        prompt="No models chosen"
        multiple
        disabled={@disabled}
      />
      <div class="ix-bands">
        <%= for band <- @bands do %>
          <div :if={band.class == @floor} id="routing-floor" class="ix-floor">
            <span class="ix-floor-label">Minimum quality</span>
            <Controls.segmented
              id="profile_capability"
              name="profile[capability]"
              value={@floor}
              options={@classes}
              disabled={@disabled}
              aria-label="Minimum quality"
            />
          </div>
          <div
            id={"routing-band-#{band.class}"}
            class={["ix-band", band.below && "is-below"]}
            data-class={band.class}
          >
            <div class="ix-band-head">
              <span class="ix-band-name">{band.label}</span>
              <span :if={band.below} class="ix-band-role">not used: below minimum</span>
              <span :if={!band.below && band.role} class="ix-band-role is-role">{band.role}</span>
            </div>
            <Narabe.Components.sortable_list
              id={"routing-band-#{band.class}-models"}
              items={band.chips}
              item_id={fn {target, _} -> Jason.encode!([target.backend, target.model]) end}
              item_label={fn {target, _} -> target.model end}
              parent={band.class}
              on_move="profile_order"
              readonly={@disabled}
              label={band.label <> " models, in order"}
              class="ix-band-models"
            >
              <:item :let={{target, index}}>
                <.band_chip
                  target={target}
                  index={index}
                  count={@count}
                  disabled={@disabled}
                  dom={@doms[target.backend <> "-" <> target.model]}
                />
              </:item>
            </Narabe.Components.sortable_list>
            <p :if={band.chips == []} class="ix-band-empty">No {band.label} model.</p>
          </div>
        <% end %>
        <div :if={@unclassed != []} id="routing-band-none" class="ix-band is-below">
          <div class="ix-band-head">
            <span class="ix-band-name">No class</span>
            <span class="ix-band-role">excluded until a class is declared</span>
          </div>
          <ol class="ix-targets ix-band-models">
            <.band_chip
              :for={{target, index} <- @unclassed}
              target={target}
              index={index}
              count={@count}
              disabled={@disabled}
              dom={@doms[target.backend <> "-" <> target.model]}
            />
          </ol>
        </div>
      </div>
    </section>
    """
  end

  attr :target, :map, required: true
  attr :index, :integer, required: true
  attr :count, :integer, required: true
  attr :disabled, :boolean, required: true
  attr :dom, :string, required: true, doc: "its id among the profile's models (`dom_slugs/1`)"

  defp band_chip(assigns) do
    target = assigns.target

    assigns =
      assign(assigns,
        value: Jason.encode!([target.backend, target.model]),
        label: "#{ProviderName.text(target.backend)} / #{target.model}",
        provider_label: ProviderName.label(target.backend),
        name: "#{target.backend} / #{target.model}",
        dom: "routing-target-#{assigns.dom}",
        facts: facts(target)
      )

    ~H"""
    <div
      id={@dom}
      class="ix-target"
      data-target={@value}
    >
      <span class="ix-grip" aria-hidden="true">⋮⋮</span>
      <span class="ix-rank" data-rank={@index + 1}></span>
      <span class="ix-tname">
        <span :if={@provider_label} class="block text-xs text-muted" data-provider-label>
          {@provider_label}
        </span>
        {@name}
        <span class="ix-tsub">
          <span :if={Map.get(@target, :fallback_for, []) != []} class="ix-fact">
            fallback only
          </span>
          <span :for={trigger <- Map.get(@target, :fallback_for, [])} class="ix-fact">
            · {trigger}
          </span>
          {if @target.local, do: "local", else: "cloud"}
          <span :for={{word, tone} <- @facts} class={["ix-fact", tone && "is-#{tone}"]}>
            · {word}
          </span>
        </span>
      </span>
      <div class="ix-moves">
        <button
          type="button"
          phx-click="profile_move"
          phx-value-target={@value}
          phx-value-direction="up"
          disabled={@disabled or @index == 0}
          aria-label={"Move #{@label} earlier"}
        >↑</button>
        <button
          type="button"
          phx-click="profile_move"
          phx-value-target={@value}
          phx-value-direction="down"
          disabled={@disabled or @index == @count - 1}
          aria-label={"Move #{@label} later"}
        >↓</button>
      </div>
    </div>
    """
  end

  @doc "Renders ordered task targets from the profile editor’s validated assigns."
  @spec task_lanes(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def task_lanes(assigns) do
    lanes = lanes(assigns.tasks, assigns.targets, assigns.judged)

    assigns =
      assign(assigns,
        lanes: lanes,
        options:
          for(
            t <- pool(assigns.targets),
            do: {"#{ProviderName.text(t.backend)} / #{t.model}", target_value(t)}
          ),
        full: length(assigns.tasks) >= 16,
        has_subagent: Enum.any?(lanes, & &1.subagent)
      )

    ~H"""
    <div id={@id} class="ix-field space-y-3" data-option="tasks">
      <div class="flex flex-wrap items-baseline justify-between gap-2">
        <span class="label">Tasks<span class="text-muted"> · required</span></span>
        <span class="text-xs text-muted">
          A task's models go first, in order. Drag within a task, or use Earlier and Later.
        </span>
      </div>
      <p :if={@lanes == []} id={"#{@id}-empty"} class="text-sm text-muted">
        No tasks yet. Add one and choose its models.
      </p>
      <div
        :for={lane <- @lanes}
        id={"#{@id}-#{lane.index}"}
        class="space-y-2 rounded-box border border-base-300 p-3"
        data-task={lane.name}
        data-status={lane.status}
      >
        <div class="flex flex-wrap items-start justify-between gap-2">
          <div :if={lane.subagent} class="w-full min-w-0 sm:w-auto sm:flex-1">
            <span class="block text-sm font-semibold">Sub-agent requests</span>
            <span class="block text-xs text-muted">
              Requests that carry an agent or parent agent id. Never offered to a judge.
            </span>
          </div>
          <div
            :if={!lane.subagent}
            class="grid w-full min-w-0 gap-2 sm:w-auto sm:flex-1 sm:grid-cols-3"
          >
            <label class="ix-field" for={"#{@id}-#{lane.index}-name"}>
              <span class="label">Name</span>
              <input
                type="text"
                id={"#{@id}-#{lane.index}-name"}
                name={"#{@name}[#{lane.index}][name]"}
                value={lane.name}
                maxlength="64"
                phx-debounce="400"
                spellcheck="false"
                autocomplete="off"
                disabled={@disabled}
                class="input input-sm w-full font-mono"
                aria-invalid={@refusals[lane.index] && "true"}
                aria-describedby={"#{@id}-#{lane.index}-sent"}
              />
              <span
                :if={!@refusals[lane.index]}
                id={"#{@id}-#{lane.index}-sent"}
                class="text-xs text-muted"
              >
                Sent as <span class="font-mono">x-ixway-task: {lane.name}</span>
              </span>
              <span
                :if={@refusals[lane.index]}
                id={"#{@id}-#{lane.index}-sent"}
                class="ix-readiness-needs text-xs"
                role="status"
              >
                {@refusals[lane.index]}
              </span>
            </label>
            <label class="ix-field sm:col-span-2" for={"#{@id}-#{lane.index}-definition"}>
              <span class="label">
                Definition<span :if={!@judged} class="text-muted"> · for a judge</span>
              </span>
              <input
                type="text"
                id={"#{@id}-#{lane.index}-definition"}
                name={"#{@name}[#{lane.index}][definition]"}
                value={lane.definition}
                maxlength="240"
                placeholder="One line the judge reads, such as: Designing systems and weighing trade-offs."
                phx-debounce="400"
                disabled={@disabled}
                class="input input-sm w-full"
              />
            </label>
          </div>
          <div class="flex items-center gap-2">
            <span
              id={"#{@id}-#{lane.index}-status"}
              class={[
                "badge badge-sm ix-badge",
                lane.status == :ready && "badge-success ix-badge-ok",
                lane.status == :needs_fix && "badge-warning ix-badge-warn"
              ]}
            >{if lane.status == :ready, do: "Ready", else: "Needs a fix"}</span>
            <button
              type="button"
              id={"#{@id}-#{lane.index}-remove"}
              class="btn btn-ghost btn-xs"
              phx-click={@event}
              phx-value-op="remove"
              phx-value-task={lane.index}
              disabled={@disabled}
              aria-label={"Remove #{lane.title}"}
            >Remove</button>
          </div>
        </div>
        <p :if={lane.problem} id={"#{@id}-#{lane.index}-problem"} class="ix-readiness-needs">
          {lane.problem}
        </p>
        <input type="hidden" name={"#{@name}[#{lane.index}][present]"} value="1" />
        <Controls.field_picker
          id={"#{@id}-#{lane.index}-targets"}
          name={"#{@name}[#{lane.index}][targets]"}
          value={lane.chosen}
          label="Models"
          options={@options}
          prompt="No models chosen"
          multiple
          disabled={@disabled}
        />
        <Narabe.Components.sortable_list
          id={"#{@id}-#{lane.index}-models"}
          items={Enum.with_index(lane.rows)}
          item_id={fn {row, _} -> row.value end}
          item_label={fn {row, _} -> row.label end}
          parent={to_string(lane.index)}
          on_move={@event}
          readonly={@disabled}
          label={"Models for #{lane.title}, in order"}
          class="ix-band-models"
        >
          <:item :let={{row, rank}}>
            <.lane_chip
              row={row}
              rank={rank}
              count={length(lane.rows)}
              lane={lane}
              dom={dom_slugs(Enum.map(lane.rows, & &1.name))[row.name]}
              id={"#{@id}-#{lane.index}"}
              event={@event}
              disabled={@disabled}
            />
          </:item>
        </Narabe.Components.sortable_list>
        <p :if={lane.rows == []} class="ix-band-empty">No model yet.</p>
      </div>
      <div class="flex flex-wrap gap-2">
        <Controls.add_button
          id={"#{@id}-add"}
          label="Add task"
          click={@event}
          values={%{op: "add"}}
          class="btn-outline"
          disabled={@disabled or @full}
        />
        <Controls.add_button
          :if={!@has_subagent}
          id={"#{@id}-add-subagent"}
          label="Add sub-agent lane"
          click={@event}
          values={%{op: "add_subagent"}}
          class="btn-outline"
          disabled={@disabled or @full}
        />
      </div>
    </div>
    """
  end

  @doc """
  A Task intent profile's lanes as `task_lanes/1` draws them, the sub-agent
  lane last: each with its `index` in the task list, `name`, `title`,
  `definition`, `subagent`, `rows` (each model's `value`, `label`, `name`,
  `provider_label`, `target` facts and whether it is `in_pool`), `chosen`,
  `problem` (the strategy's own refusal, or nil) and `status` (`:ready` or
  `:needs_fix`). The flow view (`IxwayWeb.Configure.RoutingFlow`) reads the
  same lanes, so both say the same thing about a task.
  """
  @spec lanes(tasks :: [map()], targets :: [map()], judged :: boolean()) :: [map()]
  def lanes(tasks, targets, judged) do
    pool = pool(targets)
    facts = Map.new(targets, &{{&1.backend, &1.model}, &1})
    names = Enum.frequencies_by(tasks, & &1["name"])

    {subagent, ordinary} =
      tasks
      |> Enum.with_index()
      |> Enum.map(fn {task, index} -> lane(task, index, facts, pool, names, judged) end)
      |> Enum.split_with(& &1.subagent)

    ordinary ++ subagent
  end

  defp pool(targets), do: for(t <- targets, Map.get(t, :fallback_for, []) == [], do: t)

  # One lane as the control draws it: its rows with their facts, what it
  # still needs in the strategy's own words, and a status word.
  defp lane(task, index, facts, pool, names, judged) do
    subagent = task["name"] == TaskIntent.subagent()
    targets = for %{"backend" => b, "model" => m} <- List.wrap(task["targets"]), do: {b, m}

    rows =
      for {backend, model} <- targets do
        %{
          value: Jason.encode!([backend, model]),
          label: "#{ProviderName.text(backend)} / #{model}",
          name: "#{backend} / #{model}",
          provider_label: ProviderName.label(backend),
          target: facts[{backend, model}],
          in_pool: Enum.any?(pool, &(&1.backend == backend and &1.model == model))
        }
      end

    problem = lane_problem(task, targets, rows, names, judged)

    %{
      index: index,
      name: task["name"],
      title: if(subagent, do: "Sub-agent requests", else: "task #{task["name"]}"),
      definition: task["definition"],
      subagent: subagent,
      rows: rows,
      chosen: for(row <- rows, row.in_pool, do: row.value),
      problem: problem,
      status: if(problem, do: :needs_fix, else: :ready)
    }
  end

  # The strategy's own check of this one task, so the words are the ones a
  # save would refuse it with; a name used twice and a model the profile no
  # longer has are the two things one task cannot see alone.
  defp lane_problem(task, targets, rows, names, judged) do
    shaped = %{
      name: task["name"],
      targets: for({backend, model} <- targets, do: %{backend: backend, model: model})
    }

    shaped =
      if is_binary(task["definition"]),
        do: Map.put(shaped, :definition, task["definition"]),
        else: shaped

    opts = if judged, do: [tasks: [shaped], judge: "judge"], else: [tasks: [shaped]]

    with :ok <- unique(names, task["name"]),
         :ok <- TaskIntent.validate_opts(opts),
         :ok <- in_pool(rows) do
      nil
    else
      {:error, message} -> String.capitalize(message, :ascii) <> "."
    end
  end

  defp unique(names, name),
    do: if(names[name] > 1, do: {:error, "another task has this name"}, else: :ok)

  defp in_pool(rows) do
    if Enum.all?(rows, & &1.in_pool),
      do: :ok,
      else:
        {:error,
         "a model here is not one of this profile's primary models: remove it, or add it to the profile"}
  end

  attr :row, :map, required: true
  attr :rank, :integer, required: true
  attr :count, :integer, required: true
  attr :lane, :map, required: true
  attr :dom, :string, required: true, doc: "its id among the lane's models (`dom_slugs/1`)"
  attr :id, :string, required: true
  attr :event, :string, required: true
  attr :disabled, :boolean, required: true

  defp lane_chip(assigns) do
    assigns =
      assign(assigns,
        dom: "#{assigns.id}-target-#{assigns.dom}",
        facts: if(assigns.row.target, do: facts(assigns.row.target), else: [])
      )

    ~H"""
    <div
      id={@dom}
      class="ix-target"
      data-target={@row.value}
    >
      <span class="ix-grip" aria-hidden="true">⋮⋮</span>
      <span class="ix-rank" data-rank={@rank + 1}></span>
      <span class="ix-tname">
        <span :if={@row.provider_label} class="block text-xs text-muted" data-provider-label>
          {@row.provider_label}
        </span>
        {@row.name}
        <span class="ix-tsub">
          <span :if={!@row.in_pool} class="ix-fact is-warn">not a profile model</span>
          <span :if={@row.in_pool}>{if @row.target.local, do: "local", else: "cloud"}</span>
          <span :for={{word, tone} <- @facts} class={["ix-fact", tone && "is-#{tone}"]}>
            · {word}
          </span>
        </span>
      </span>
      <div class="ix-moves">
        <button
          type="button"
          phx-click={@event}
          phx-value-op="move"
          phx-value-task={@lane.index}
          phx-value-target={@row.value}
          phx-value-direction="up"
          disabled={@disabled or @rank == 0}
          aria-label={"Move #{@row.label} earlier in #{@lane.title}"}
        >↑</button>
        <button
          type="button"
          phx-click={@event}
          phx-value-op="move"
          phx-value-task={@lane.index}
          phx-value-target={@row.value}
          phx-value-direction="down"
          disabled={@disabled or @rank == @count - 1}
          aria-label={"Move #{@row.label} later in #{@lane.title}"}
        >↓</button>
        <button
          type="button"
          phx-click={@event}
          phx-value-op="remove_target"
          phx-value-task={@lane.index}
          phx-value-target={@row.value}
          disabled={@disabled}
          aria-label={"Remove #{@row.label} from #{@lane.title}"}
        >✕</button>
      </div>
    </div>
    """
  end

  defp target_value(target), do: Jason.encode!([target.backend, target.model])

  # Enabled, priced and healthy, each as a word.
  defp facts(target) do
    [
      if(target.enabled, do: {"enabled", nil}, else: {"not enabled", "warn"}),
      case target.price do
        :priced -> {"priced", nil}
        :subscription -> {"subscription", nil}
        :unpriced -> {"unpriced", "warn"}
      end,
      cond do
        target.cooling_ms > 0 ->
          {"cooling down #{div(target.cooling_ms, 1000) + 1} s", "warn"}

        target.latency ->
          {"#{DurationText.format(round(target.latency.ttft_ms))} first byte", nil}

        true ->
          {"no recent samples", nil}
      end
    ]
  end

  # The role a two-class strategy gives each class: where it starts and
  # where it escalates.
  defp roles(module, opts) do
    keys = Enum.map(Catalog.options(module), & &1.key)

    if :capable in keys and :efficient in keys,
      do: %{
        (opts["efficient"] || "standard") => "starts on",
        (opts["capable"] || "frontier") => "escalates to"
      },
      else: %{}
  end
end
