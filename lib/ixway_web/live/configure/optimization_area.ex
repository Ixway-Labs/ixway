defmodule IxwayWeb.Configure.OptimizationArea do
  @moduledoc """
  Gateway › Optimization: compression (request shaping, ADR-0254), the
  prompt cache and the semantic cache. Compression has its own panel, where
  consent is stated at the point of change (ADR-0032) and again in the
  review dialog; the caches are settings rows.
  """

  use IxwayWeb, :html

  alias Ixway.Operator.Settings
  alias Ixway.Shape
  alias Ixway.Shape.Quality
  alias IxwayWeb.Configure.{ChangeLog, Review, SettingRow}
  alias IxwayWeb.{Drill, TimeText}

  @behaviour IxwayWeb.Configure.Area

  @impl true
  def tab(%{tab: "shaping"} = assigns) do
    assigns = assign(assigns, :shaping, staged(assigns.shaping, assigns.draft))

    ~H"""
    <details
      id="settings-shaping-panel"
      open
      class="rounded-box border border-base-300 bg-base-100"
    >
      <summary class="flex cursor-pointer flex-wrap items-center justify-between gap-x-4 gap-y-2 px-4 py-3 hover:bg-base-200/50">
        <span>
          <span class="block font-medium">Compression (request shaping)</span>
          <span class="block text-xs text-base-content/60">
            Compression controls and each method's measured impact
          </span>
        </span>
        <span class="flex items-center gap-2">
          <span class={[
            "badge badge-sm",
            "badge-ghost"
          ]}>
            compression {if @shaping.enabled, do: "on", else: "off"}
          </span>
          <span class={[
            "badge badge-sm",
            "badge-ghost"
          ]}>
            retrieval {if @shaping.retrieval, do: "on", else: "off"}
          </span>
        </span>
      </summary>
      <div id="settings-shaping" class="divide-y divide-base-300 text-sm">
        <div class="flex flex-wrap items-start gap-4 px-4 py-3">
          <div class="min-w-0 flex-1">
            <p class="font-medium">{@shaping.text.enabled.title}</p>
            <p class="text-xs text-base-content/60">
              {@shaping.text.enabled.description}
            </p>
            <p id="shaping-consent" class="mt-1 text-sm text-base-content/70">
              {@shaping.text.enabled.consent}
            </p>
          </div>
          <div class="flex items-center gap-2">
            <span
              id="shaping-state"
              class={[
                "badge badge-sm",
                "badge-ghost"
              ]}
            >
              {if @shaping.enabled, do: "on", else: "off"}
            </span>
            <span class="text-xs text-base-content/60">from {@shaping.enabled_source}</span>
            <span
              :if={@shaping.enabled_pinned}
              id="shaping-locked"
              class="badge badge-sm badge-neutral"
            >
              <.icon name="hero-lock-closed" class="size-3" /> set by environment
            </span>
            <.panel_toggle
              :if={not @shaping.enabled_pinned}
              id="shaping-toggle"
              key="shaping.enabled"
              revision={@setting_revisions["shaping.enabled"]}
              checked={@shaping.enabled_draft}
              staged={@shaping.staged["shaping.enabled"]}
              disabled={!@can_manage_configuration}
              label="Compress requests"
            />
          </div>
        </div>

        <div class="flex flex-wrap items-start gap-4 px-4 py-3">
          <div class="min-w-0 flex-1">
            <p class="font-medium">{@shaping.text.retrieval.title}</p>
            <p id="retrieval-description" class="text-xs text-base-content/60">
              {@shaping.text.retrieval.description}
              <.link
                navigate={~p"/api-docs" <> "#operation-retrieveShapedOriginal"}
                class="link"
              >How to connect a client</.link>
            </p>
            <p id="retrieval-consent" class="mt-1 text-sm text-base-content/70">
              {@shaping.text.retrieval.consent}
            </p>
          </div>
          <div class="flex items-center gap-2">
            <span
              id="retrieval-state"
              class={[
                "badge badge-sm",
                "badge-ghost"
              ]}
            >
              {if @shaping.retrieval, do: "on", else: "off"}
            </span>
            <span class="text-xs text-base-content/60">from {@shaping.retrieval_source}</span>
            <span
              :if={@shaping.retrieval_pinned}
              id="retrieval-locked"
              class="badge badge-sm badge-neutral"
            >
              <.icon name="hero-lock-closed" class="size-3" /> set by environment
            </span>
            <.panel_toggle
              :if={not @shaping.retrieval_pinned}
              id="retrieval-toggle"
              key="shaping.retrieval"
              revision={@setting_revisions["shaping.retrieval"]}
              checked={@shaping.retrieval_draft}
              staged={@shaping.staged["shaping.retrieval"]}
              disabled={!@can_manage_configuration}
              label="Retrieve original results"
            />
          </div>
        </div>

        <details id="shaping-methods">
          <summary class="cursor-pointer px-4 py-3 text-sm font-medium">
            Compression methods &amp; evidence
          </summary>
          <form
            id="shaping-families-form"
            phx-change="stage_setting"
            phx-submit="stage_setting"
            class="px-4 py-3"
            data-dirty={@shaping.staged["shaping.families"] && "true"}
          >
            <input type="hidden" name="setting[key]" value="shaping.families" />
            <input
              type="hidden"
              name="setting[revision]"
              value={@setting_revisions["shaping.families"]}
            />
            <input type="hidden" name="setting[value][]" value="" />
            <div class="flex items-baseline justify-between gap-4">
              <p class="font-medium">
                {@shaping.text.families.title}
                <span
                  :if={@shaping.staged["shaping.families"]}
                  id="families-staged"
                  class="ix-tag is-changed"
                >
                  unsaved
                </span>
              </p>
              <span class="text-xs text-base-content/60">
                from {@shaping.families_source}
                <span
                  :if={@shaping.families_pinned}
                  id="families-locked"
                  class="badge badge-xs badge-neutral ml-1"
                >
                  set by environment
                </span>
              </span>
            </div>
            <p class="text-xs text-base-content/60">
              {@shaping.text.families.description}
            </p>

            <div class="mt-2 overflow-x-auto">
              <table id="shaping-families" class="table table-sm">
                <thead>
                  <tr>
                    <th>Family</th>
                    <th class="whitespace-normal">
                      Projected token impact (14 days, priced traffic)
                    </th>
                    <th class="whitespace-normal">Measured quality impact (benchmark)</th>
                    <th scope="col"><span class="sr-only">Savings details</span></th>
                  </tr>
                </thead>
                <tbody>
                  <%!-- A family's measured savings live on the statement's shaping table. --%>
                  <tr :for={family <- @shaping.families} id={"family-#{family.name}"}>
                    <td class="min-w-64">
                      <label class="flex flex-wrap items-center gap-x-2 gap-y-1">
                        <input
                          type="checkbox"
                          name="setting[value][]"
                          value={family.name}
                          checked={family.allowed}
                          disabled={
                            !@can_manage_configuration or @shaping.families_pinned or
                              not is_nil(family.gate)
                          }
                          class="checkbox checkbox-sm"
                        />
                        <span class="font-mono text-xs">{family.name}</span>
                        <span :if={family.lossy} class="badge badge-xs badge-warning">lossy</span>
                        <span
                          :if={family.gate}
                          id={"family-gate-#{family.name}"}
                          class="basis-full text-xs text-base-content/60"
                        >
                          {family.gate}
                        </span>
                      </label>
                      <p id={"family-desc-#{family.name}"} class="mt-1 text-xs text-base-content/60">
                        {family.description}
                        <.link
                          id={"family-guide-#{family.name}"}
                          href={Ixway.Docs.url(family.doc)}
                          target="_blank"
                          class="link"
                        >
                          Guide
                        </.link>
                      </p>
                    </td>
                    <td id={"projection-#{family.name}"} class="text-xs">
                      {projection_text(@projection, family.name)}
                    </td>
                    <td id={"quality-#{family.name}"} class="text-xs">
                      {quality_text(family.quality)}
                    </td>
                    <td class="text-right">
                      <.drill
                        id={"family-#{family.name}-savings"}
                        href={Drill.to({:shaping_family, family.name}, %{via: :settings})}
                        kind={:scope}
                        label="Family savings on the statement"
                      />
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
            <.disclosure
              id="shaping-evidence-note"
              summary="How impact and quality are measured"
              class="mt-2"
            >
              <.fact_list>
                <:item label="Default">No method is on by default</:item>
                <:item label="Projected impact">
                  Estimated compression over this deployment's recorded traffic
                </:item>
                <:item label="Measured quality">
                  The benchmark harness runs the same tasks with and without a method and compares cost per
                  solved task; the figure names its run
                </:item>
                <:item label="Lossy methods">
                  Locked until a run shows no higher cost; original results must be retrievable
                </:item>
              </.fact_list>
            </.disclosure>
          </form>
        </details>
      </div>
    </details>

    <SettingRow.groups
      area={@area}
      id="shaping-advanced-controls"
      scope={@current_scope}
      groups={@page_rows}
    />
    <details class="ix-group" id="recent-compression-changes">
      <summary><span class="ix-group-title">Recent compression changes</span></summary>
      <ul id="shaping-history" class="space-y-1 px-4 py-3 text-xs">
        <li :if={@shaping.history == []} class="text-base-content/60">
          No changes recorded.
        </li>
        <li :for={change <- @shaping.history} id={"change-#{change.id}"}>
          <span class="font-mono">{TimeText.display(change.inserted_at, :minute)}</span>
          · {change.source} set <span class="font-mono">{change.setting_key}</span>
          to <span class="font-mono">{inspect(change.new_value["value"])}</span>
          (was <span class="font-mono">{inspect(change.old_value && change.old_value["value"])}</span>)
        </li>
      </ul>
    </details>
    """
  end

  def tab(assigns) do
    ~H"""
    <SettingRow.page
      :if={@page_rows != []}
      area={@area}
      tab={@tab}
      groups={@page_rows}
      scope={@current_scope}
    />
    """
  end

  @impl true
  def events, do: []

  attr :id, :string, required: true
  attr :key, :string, required: true
  attr :revision, :integer, required: true
  attr :checked, :boolean, required: true
  attr :staged, :boolean, default: false
  attr :disabled, :boolean, required: true
  attr :label, :string, required: true

  # A panel switch stages like any setting row (ADR-0248 decision 2): what
  # turning it on or off implies is said in the review dialog.
  defp panel_toggle(assigns) do
    ~H"""
    <form id={@id <> "-form"} phx-change="stage_setting" class="flex items-center gap-2">
      <input type="hidden" name="setting[key]" value={@key} />
      <input type="hidden" name="setting[revision]" value={@revision} />
      <Controls.toggle
        id={@id}
        name="setting[value]"
        checked={@checked}
        disabled={@disabled}
        aria-label={@label}
      />
      <span :if={@staged} id={@id <> "-staged"} class="ix-tag is-changed">unsaved</span>
    </form>
    """
  end

  # The panel shows the page's draft: a staged switch or method list in its
  # control, marked unsaved. The state badges keep saying what is in force.
  defp staged(shaping, draft) do
    allowed = Review.staged(draft, "shaping.families", shaping.allowed)

    %{shaping | families: Enum.map(shaping.families, &%{&1 | allowed: &1.name in allowed})}
    |> Map.put(:enabled_draft, Review.staged(draft, "shaping.enabled", shaping.enabled) == true)
    |> Map.put(
      :retrieval_draft,
      Review.staged(draft, "shaping.retrieval", shaping.retrieval) == true
    )
    |> Map.put(
      :staged,
      Map.new(
        ~w(shaping.enabled shaping.retrieval shaping.families),
        &{&1, Map.has_key?(draft, &1)}
      )
    )
  end

  # The two shaping settings, each with the layer it resolved from and
  # locked when the environment holds it; per family, the allowlist
  # membership beside the measured quality figure. The projected figure
  # arrives asynchronously (`:projection`). What each setting means and
  # what consenting to it implies lives here with the control, not in the
  # store (ADR-0032: consent at the point of change).
  @shaping_text %{
    enabled: %{
      title: "Compress requests",
      description:
        "Compress eligible tool results for new sessions. Turning off applies immediately " <>
          "and breaks each live compressed session's prompt cache once.",
      consent:
        "Your provider receives compressed content. Original client bytes remain the basis for identity and billing."
    },
    families: %{
      title: "Compression methods",
      description:
        "Choose the compression methods new sessions use. Projected token impact and measured quality are shown separately."
    },
    retrieval: %{
      title: "Retrieve original results",
      description:
        "Required for lossy methods. Each client connects to this gateway's /mcp endpoint with its key " <>
          "to fetch an original when it needs one.",
      consent:
        "Originals are held in this node's memory for 30 minutes after last use, readable by the originating key. " <>
          "Turning retrieval off breaks existing retrieval markers; turn compression off to stop live compression."
    }
  }

  # What each method compresses, in a line, and its section of the
  # optimization guide, which carries the example. Every shipped family must
  # have an entry: `shaping/0` fetches it.
  @family_text %{
    "json_array" => %{
      description: "JSON arrays of five or more objects with the same keys, written as a table.",
      doc: "optimization#method-json-array"
    },
    "search" => %{
      description: "grep and ripgrep results, with matches grouped under each file path.",
      doc: "optimization#method-search"
    },
    "diff" => %{
      description: "Unified diffs, without the file header lines git repeats.",
      doc: "optimization#method-diff"
    },
    "log" => %{
      description: "Log output, with repeated lines and repeated line starts written once.",
      doc: "optimization#method-log"
    },
    "extractive_text" => %{
      description:
        "Long plain-text output; keeps the lines most likely to matter and elides the rest.",
      doc: "optimization#method-extractive-text"
    },
    "sampling" => %{
      description: "Long JSON lists and long text; keeps unusual items and a spread of the rest.",
      doc: "optimization#method-sampling"
    }
  }

  @doc "The compression panel's state: both switches, the method allowlist and recent changes."
  @spec shaping() :: map()
  def shaping do
    {:ok, enabled} = Settings.resolve("shaping.enabled")
    {:ok, allowlist} = Settings.resolve("shaping.families")
    {:ok, retrieval} = Settings.resolve("shaping.retrieval")
    allowed = allowlist.value || []

    %{
      enabled: enabled.value == true,
      enabled_source: enabled.source,
      # An unparseable value still holds the variable, so `put/4` still
      # refuses: the control is locked either way, and the banner above says
      # which of the two it is.
      enabled_pinned: SettingRow.pinned?(enabled),
      allowed: allowed,
      families_source: allowlist.source,
      families_pinned: SettingRow.pinned?(allowlist),
      retrieval: retrieval.value == true,
      retrieval_source: retrieval.source,
      retrieval_pinned: SettingRow.pinned?(retrieval),
      families:
        for module <- Shape.available_families() do
          name = to_string(module.family())
          lossy = Shape.lossy?(module)

          text = Map.fetch!(@family_text, name)

          %{
            name: name,
            module: module,
            description: text.description,
            doc: text.doc,
            allowed: name in allowed,
            quality: Quality.for_family(name),
            lossy: lossy,
            # Why the store cannot enable this family right now, or nil. The
            # two gates, in the order the operator clears them.
            gate: if(lossy, do: family_gate(name, retrieval.value == true))
          }
        end,
      text: @shaping_text,
      history: ChangeLog.settings_under("shaping.")
    }
  end

  defp family_gate(_name, false), do: "Turn on “Retrieve original results” above first."

  # The benchmark harness replays tasks through ixway with a method on
  # and off; its committed result is what clears a lossy method.
  defp family_gate(name, true),
    do:
      if(Quality.cleared?(name),
        do: nil,
        else: "Locked until a benchmark run shows it does not raise cost per solved task."
      )

  defp projection_text(state, _name) when state in [nil, :loading], do: "computing…"
  defp projection_text(:failed, _name), do: "unavailable"

  defp projection_text(%{families: families}, name) do
    case Map.get(families, String.to_existing_atom(name)) do
      nil ->
        "no recorded traffic in this family"

      %{saving_pct: saving, share_of_eligible_pct: share, resends: resends} ->
        "#{points(saving)} of its bytes · #{points(share)} of eligible bytes · #{delimit(resends)} re-sends"
    end
  end

  defp quality_text(nil), do: "not measured yet"

  # A measured zero-eligibility result is not the same as no run, and not the
  # same as a zero-cost delta: the family had no foldable block in the measured
  # traffic, so there is no cost delta to state.
  defp quality_text(%{eligible_blocks: 0, tasks: tasks, manifest: manifest}) do
    "no foldable blocks in this traffic over #{tasks || "—"} tasks · #{manifest || "manifest missing"}"
  end

  defp quality_text(%{cost_per_solved_task_delta_pct: delta, tasks: tasks, manifest: manifest}) do
    "cost per solved task #{format_delta(delta)} over #{tasks || "—"} tasks · #{manifest || "manifest missing"}"
  end

  defp format_delta(nil), do: "—"
  defp format_delta(delta) when delta > 0, do: "+#{points(delta)}"
  defp format_delta(delta), do: points(delta)

  # The stored deltas and savings are already percentages (`-0.8` is 0.8% less),
  # so they take the one-decimal form without the shared ×100 of `percent/1`.
  defp points(nil), do: "—"
  defp points(value), do: :erlang.float_to_binary(value / 1, decimals: 1) <> "%"
end
