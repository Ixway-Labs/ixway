defmodule IxwayWeb.Configure.ProvidersComponents do
  @moduledoc """
  The parts of Gateway › Providers & Models: the providers table with health,
  the models table, the Model specs dialog, and the Add-provider wizard.
  `IxwayWeb.ProviderManagerComponent` owns their state; these draw it.

  The models table and Model specs stage into the page's review draft: their
  forms post `stage_model` and `stage_model_specs` to the page, never to the
  component, and nothing they change is saved until the review bar's Save.
  """

  use IxwayWeb, :html

  alias IxwayWeb.{Charts, ProviderName, TimeText}
  alias IxwayWeb.Configure.ProvidersComponents.Wizard
  alias IxwayWeb.Configure.ProvidersModels

  @capabilities ~w(tools vision thinking audio completion)

  @doc "The capabilities a model can declare."
  @spec capabilities() :: [String.t()]
  def capabilities, do: @capabilities

  @doc """
  The models table's Show filters on a provider tab. Self-hosted rows live
  only on Local Providers, so the other tabs do not offer that filter.
  """
  @spec shows(tab :: String.t() | nil) :: [String.t()]
  def shows("local"), do: ~w(all enabled unpriced self_hosted)
  def shows(_tab), do: ~w(all enabled unpriced)

  @doc "The models table's Group by choices; the first is the default."
  @spec groupings() :: [String.t()]
  def groupings, do: ~w(quality capability)

  # ── Providers table ────────────────────────────────────────────────────

  attr :cards, :list, required: true, doc: "one map per provider, in the order to draw"
  attr :sort, :any, required: true, doc: "the `{field, direction}` in effect"
  attr :notices, :map, default: %{}
  attr :references, :map, default: %{}
  attr :discovering, :string, default: nil, doc: "the provider whose models are being discovered"
  attr :target, :any, required: true

  @doc """
  Every provider in one sortable table: its state word, kind, endpoint,
  enabled models, what those models can do, one health figure and its
  ⋯ menu. A row opens the provider's editor (a ChatGPT connection's row opens
  its account); every other act is a named item in the menu, answered by
  `target`.
  """
  @spec providers_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def providers_table(assigns) do
    ~H"""
    <div class="ix-scroll-x overflow-x-auto rounded-box border border-base-300 bg-base-100">
      <table id="provider-connections" class="table table-sm">
        <thead>
          <tr>
            <.sort_header
              :for={{label, field} <- provider_columns()}
              label={label}
              field={field}
              table="provider-connections"
              sort={@sort}
              event="sort_providers"
              target={@target}
            />
            <th scope="col">Endpoint</th>
            <th scope="col" class="whitespace-nowrap">Capabilities</th>
            <th scope="col">Traffic</th>
            <th scope="col" class="sticky right-0 border-l border-base-300">
              <span class="sr-only">Actions</span>
            </th>
          </tr>
        </thead>
        <tbody>
          <tr :for={card <- @cards} id={"connection-#{card.id}"} class="align-top">
            <td class="min-w-44 max-w-64 whitespace-normal">
              <a
                :if={!card.codex_account}
                id={"connection-#{card.id}-open"}
                href="#"
                data-row-link
                phx-click="edit_provider"
                phx-value-id={card.id}
                phx-target={@target}
                title={card.id}
                class="link link-hover text-sm font-medium"
              >
                <ProviderName.name
                  backend={card.id}
                  label={card.label}
                  id={"connection-#{card.id}-name"}
                  class="flex flex-col"
                />
              </a>
              <.link
                :if={card.codex_account}
                id={"connection-#{card.id}-open"}
                navigate={IxwayWeb.Configure.area_path("providers") <> "#codex-account-#{card.codex_account}"}
                data-row-link
                title={card.id}
                class="link link-hover text-sm font-medium"
              >
                <ProviderName.name
                  backend={card.id}
                  label={card.label}
                  id={"connection-#{card.id}-name"}
                  class="flex flex-col"
                />
              </.link>
              <p :if={card.state == :admission_closed} class="mt-1 text-xs text-warning">
                An owner must review local resource custody in Model specs before inference can start.
              </p>
              <p
                :if={card.pending}
                id={"connection-#{card.id}-handoff"}
                class="mt-1 text-xs text-warning"
              >
                Waiting for resource handoff: {card.pending.from} → {card.pending.to}. Existing work must finish; the latest configured state resumes automatically.
              </p>
              <p
                :if={card.account_state}
                id={"connection-#{card.id}-account-state"}
                class="mt-1 text-xs text-warning"
              >
                {card.account_state}
              </p>
              <div :if={@notices[card.id]} id={"discovery-notice-#{card.id}"} class="mt-1">
                <div
                  role={if(@notices[card.id].outcome == :failed, do: "alert", else: "status")}
                  class={[
                    "alert alert-soft px-2 py-1 text-xs",
                    notice_class(@notices[card.id].outcome)
                  ]}
                >
                  <span>{@notices[card.id].text}</span>
                </div>
              </div>
            </td>
            <td>
              <.status_badge
                id={"connection-#{card.id}-state"}
                kind={:connection}
                status={card.state}
              />
            </td>
            <td class="min-w-32 text-sm text-muted">{card.kind}</td>
            <td id={"connection-#{card.id}-models"} class="whitespace-nowrap font-mono text-sm">
              {card.models_label}
            </td>
            <td class="max-w-40">
              <span class="block truncate font-mono text-xs text-muted" title={card.endpoint}>
                {card.endpoint}
              </span>
            </td>
            <td id={"connection-#{card.id}-capabilities"} class="min-w-40">
              <span :if={card.capabilities == []} class="text-muted">—</span>
              <span :if={card.capabilities != []} class="flex flex-wrap gap-1">
                <.chip :for={capability <- card.capabilities}>{capability}</.chip>
              </span>
            </td>
            <td class="min-w-28">
              <span class="font-mono text-sm text-muted">{card.metric}</span>
              <Charts.meter
                :if={card.meter}
                id={"connection-#{card.id}-load"}
                label="In flight"
                value={card.meter.value}
                limit={card.meter.limit}
                unit={:count}
                size={:compact}
              />
            </td>
            <td
              id={"connection-#{card.id}-actions"}
              class="sticky right-0 border-l border-base-300 bg-base-100 text-right"
            >
              <Controls.row_menu
                id={"connection-#{card.id}-more"}
                label={"Actions for provider #{card.id}"}
              >
                <:item
                  id={"connection-#{card.id}-edit"}
                  label={if card.codex_account, do: "Edit label", else: "Edit"}
                  icon="hero-pencil-square"
                  click="edit_provider"
                  values={%{id: card.id}}
                  target={@target}
                />
                <:item
                  :if={card.codex_account}
                  id={"connection-#{card.id}-codex"}
                  label="Manage account"
                  navigate={IxwayWeb.Configure.area_path("providers") <> "#codex-account-#{card.codex_account}"}
                />
                <:item
                  :if={card.codex_account && card.state == :reauth}
                  id={"connection-#{card.id}-reconnect"}
                  label="Reconnect ChatGPT"
                  navigate={
                    IxwayWeb.Configure.tab_path("providers", nil, codex_account: card.codex_account) <>
                      "#codex-device-login"
                  }
                />
                <:item
                  id={"connection-#{card.id}-discover"}
                  label={if @discovering == card.id, do: "Discovering…", else: "Discover models"}
                  icon="hero-arrow-path"
                  click="discover_models"
                  values={%{id: card.id}}
                  target={@target}
                  disabled={@discovering != nil}
                />
                <:item
                  id={"connection-#{card.id}-#{if card.lifecycle == :ready, do: "drain", else: "resume"}"}
                  label={if card.lifecycle == :ready, do: "Drain", else: "Resume"}
                  click="backend_lifecycle"
                  values={
                    %{
                      id: card.id,
                      state: if(card.lifecycle == :ready, do: "draining", else: "ready")
                    }
                  }
                  target={@target}
                  disabled={card.lifecycle != :ready and not is_nil(card.pending)}
                />
                <:item
                  :if={card.lifecycle != :disabled}
                  id={"connection-#{card.id}-disable"}
                  label="Disable"
                  click="backend_lifecycle"
                  values={%{id: card.id, state: "disabled"}}
                  target={@target}
                />
                <:item
                  :if={@references[card.id]}
                  id={"connection-#{card.id}-references"}
                  label={"Used by #{Enum.join(@references[card.id], ", ")}"}
                  icon="hero-arrows-right-left"
                  navigate={IxwayWeb.Configure.tab_path("routing", "profiles")}
                />
                <:item
                  id={"connection-#{card.id}-delete"}
                  label={if card.codex_account, do: "Stop routing", else: "Delete provider"}
                  click="delete_provider"
                  values={%{id: card.id}}
                  target={@target}
                  disabled={Map.has_key?(@references, card.id)}
                  danger
                  confirm={card.delete_confirm}
                />
              </Controls.row_menu>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp provider_columns,
    do: [{"Provider", :id}, {"State", :state}, {"Kind", :kind}, {"Models", :models}]

  @doc "The fields the providers table sorts on, and the direction each starts in."
  @spec provider_sorts() :: %{atom() => :asc | :desc}
  def provider_sorts, do: %{id: :asc, state: :asc, kind: :asc, models: :desc}

  defp notice_class(:failed), do: "alert-warning"
  defp notice_class(:discovered), do: "alert-success"
  defp notice_class(_not_verified), do: "border border-base-300"

  # ── Models table ───────────────────────────────────────────────────────

  attr :rows, :list, required: true, doc: "the rows to draw, staged values applied"
  attr :total, :integer, required: true
  attr :matching, :integer, required: true
  attr :query, :string, required: true
  attr :show, :string, required: true
  attr :shows, :list, required: true, doc: "the Show filters this tab offers"
  attr :group, :string, required: true, doc: "the Group by choice"

  attr :group_counts, :map,
    default: %{},
    doc: "the number of matching rows in each group, before the display limit"

  attr :enabled_count, :integer, default: 0
  attr :provider, :list, default: [], doc: "the selected providers"
  attr :providers, :list, default: [], doc: "the provider ids that have rows"
  attr :counts, :map, required: true
  attr :off_keys, :list, required: true, doc: "the matching rows that are off"
  attr :selected, :string, default: nil
  attr :show_all, :boolean, required: true
  attr :disabled, :boolean, default: false

  attr :benchmark_sources, :list,
    default: [],
    doc: "enabled benchmark sources and when each was fetched"

  attr :benchmarks_refreshing, :boolean, default: false
  attr :target, :any, required: true

  @doc """
  The models table: a toggle and a quality class per model, staged into the
  page's draft, with its price, a Model specs summary and the routing profiles
  that use it. A row opens its Model specs.
  """
  @spec models_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def models_table(assigns) do
    ~H"""
    <section
      id="provider-models"
      aria-label="Models"
      class="min-w-0 flex-1 overflow-hidden rounded-box border border-base-300 bg-base-100"
    >
      <div class="flex flex-wrap items-center gap-2 border-b border-base-300 p-3">
        <.form
          for={%{}}
          as={:filter}
          id="model-filter"
          phx-change="filter"
          phx-submit="filter"
          phx-target={@target}
          class="flex flex-wrap items-center gap-2"
        >
          <label class="input input-sm w-full sm:w-64">
            <.icon name="hero-magnifying-glass" class="size-4 text-muted" />
            <input
              type="search"
              name="filter[query]"
              value={@query}
              placeholder={"Filter #{@total} models"}
              aria-label="Filter models"
              phx-debounce="200"
            />
          </label>
          <IxwayWeb.CoreComponents.native_picker
            id="model-filter-provider"
            name="filter[provider][]"
            multiple
            aria-label="Provider"
            class="select select-sm w-full sm:w-auto"
          >
            {Phoenix.HTML.Form.options_for_select(
              [{"All providers", ""} | Enum.map(@providers, &{ProviderName.text(&1), &1})],
              @provider
            )}
          </IxwayWeb.CoreComponents.native_picker>
          <Controls.segmented
            id="model-filter-show"
            name="filter[show]"
            value={@show}
            aria-label="Show"
            options={show_options(@shows, @counts)}
          />
          <span class="flex items-center gap-2">
            <span id="model-filter-group-label" class="text-xs text-muted">Group by</span>
            <Controls.segmented
              id="model-filter-group"
              name="filter[group]"
              value={@group}
              aria-labelledby="model-filter-group-label"
              options={[{"Quality", "quality"}, {"Capability", "capability"}]}
            />
          </span>
        </.form>
        <span class="grow"></span>
        <p :if={@benchmark_sources != []} id="benchmark-freshness" class="text-xs text-muted">
          Benchmarks: {benchmark_freshness(@benchmark_sources)} ·
          <button
            id="refresh-benchmarks"
            type="button"
            phx-click="refresh_benchmarks"
            phx-target={@target}
            disabled={@disabled or @benchmarks_refreshing}
            class="link"
          >
            {if @benchmarks_refreshing, do: "Refreshing…", else: "Refresh"}
          </button>
        </p>
        <.form
          :if={@off_keys != []}
          for={%{}}
          as={:discovered}
          id="enable-discovered"
          phx-submit="enable_discovered"
        >
          <input :for={key <- @off_keys} type="hidden" name="discovered[keys][]" value={key} />
          <button class="btn btn-outline btn-sm" disabled={@disabled}>
            Enable all discovered
          </button>
        </.form>
      </div>
      <div class="ix-scroll-x overflow-x-auto">
        <%!-- sort: none — models list by provider then id; the filter narrows a long list --%>
        <table id="provider-model-table" class="table table-sm">
          <thead>
            <tr>
              <th class="w-14">On</th>
              <th>Model</th>
              <th>Quality class</th>
              <th>Price in / out · 1M</th>
              <th>Specs</th>
              <th>Used by</th>
              <th><span class="sr-only">Actions</span></th>
            </tr>
          </thead>
          <tbody
            :for={rows <- Enum.chunk_by(@rows, & &1.group.id)}
            id={"provider-models-group-" <> hd(rows).group.id}
            data-group={hd(rows).group.id}
          >
            <tr class="bg-base-200/60">
              <th
                colspan="7"
                scope="rowgroup"
                id={"provider-models-group-" <> hd(rows).group.id <> "-title"}
                class="text-xs font-semibold"
              >
                {hd(rows).group.label}
                <span class="font-normal text-muted">
                  · {Map.get(@group_counts, hd(rows).group.id, length(rows))}
                  {if Map.get(@group_counts, hd(rows).group.id, length(rows)) == 1,
                    do: "model",
                    else: "models"}
                </span>
              </th>
            </tr>
            <tr
              :for={row <- rows}
              id={row.dom}
              class={[row.key == @selected && "bg-base-150"]}
              aria-selected={to_string(row.key == @selected)}
            >
              <td>
                <.form
                  for={%{}}
                  as={:model}
                  id={row.dom <> "-form"}
                  phx-change="stage_model"
                >
                  <input type="hidden" name="model[backend]" value={row.backend} />
                  <input type="hidden" name="model[model]" value={row.model} />
                  <Controls.toggle
                    id={row.dom <> "-enabled"}
                    name="model[enabled]"
                    checked={row.enabled}
                    disabled={@disabled}
                    aria-label={"Serve #{row.model} on #{row.backend}"}
                  />
                </.form>
              </td>
              <td class="max-w-72">
                <span
                  :for={label <- List.wrap(row.provider_label)}
                  id={row.dom <> "-provider-label"}
                  class="block truncate text-xs text-muted"
                >
                  {label}
                </span>
                <span class="block truncate font-mono text-xs" title={"#{row.backend} / #{row.model}"}>
                  <span class="text-muted">{row.backend} /</span> {row.model}
                </span>
                <span
                  :if={row.lifecycle}
                  id={row.dom <> "-lifecycle"}
                  data-status={row.lifecycle}
                  class={[
                    "badge badge-xs badge-soft mt-1",
                    if(row.lifecycle == "retired", do: "badge-error", else: "badge-warning")
                  ]}
                >
                  {row.lifecycle}
                </span>
                <span :if={row[:availability_note]} class="block text-xs text-muted">{row.availability_note}</span>
                <span
                  :if={row.changes != %{}}
                  id={row.dom <> "-staged"}
                  class="ix-tag is-changed mt-1"
                >
                  changed
                </span>
              </td>
              <td class="[&_.ix-segmented]:flex-nowrap! [&_.btn]:h-7 [&_.btn]:min-h-7 [&_.btn]:px-2">
                <Controls.segmented
                  id={row.dom <> "-class"}
                  name="model[class]"
                  value={row.class}
                  form={row.dom <> "-form"}
                  disabled={@disabled}
                  aria-label={"Quality class of #{row.model}"}
                  options={[{"—", ""} | ProvidersModels.classes()]}
                />
                <.benchmark_hint row={row} disabled={@disabled} target={@target} />
              </td>
              <td class={["font-mono text-xs", row.price.unpriced && "text-warning"]}>
                {row.price.text}
              </td>
              <td class="text-xs">
                <a
                  id={row.dom <> "-specs"}
                  href="#"
                  data-row-link
                  phx-click="select"
                  phx-value-key={row.key}
                  phx-value-return={row.dom <> "-specs"}
                  phx-target={@target}
                  class="link link-hover text-left"
                >
                  {row.specs}
                </a>
              </td>
              <td class="font-mono text-xs">{if row.used_by == 0, do: "—", else: row.used_by}</td>
              <td class="text-right">
                <Controls.row_menu id={row.dom <> "-menu"} label={"Actions for model #{row.model}"}>
                  <:item
                    id={row.dom <> "-menu-specs"}
                    label="Model specs"
                    icon="hero-adjustments-horizontal"
                    click="select"
                    values={%{key: row.key, return: row.dom <> "-menu-button"}}
                    target={@target}
                  />
                  <:item
                    :if={row.used_by > 0}
                    id={row.dom <> "-menu-profiles"}
                    label="Routing profiles"
                    icon="hero-arrows-right-left"
                    navigate={IxwayWeb.Configure.tab_path("routing", "profiles")}
                  />
                </Controls.row_menu>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      <p :if={@total == 0} class="p-4 text-sm text-muted">
        No models yet. Discover them from a provider, or add a provider above.
      </p>
      <div
        :if={@total > 0 and @matching == 0}
        id="provider-models-empty"
        class="flex flex-wrap items-center gap-x-2 p-4 text-sm text-muted"
      >
        <p :if={@show == "enabled" and @enabled_count == 0}>
          No models are enabled here yet. Enable them from the full list.
        </p>
        <p :if={@show != "enabled" or @enabled_count > 0}>No models match this filter.</p>
        <button
          :if={@show != "all"}
          id="provider-models-view-all"
          type="button"
          phx-click={
            JS.push("filter",
              value: %{filter: %{query: @query, show: "all", provider: @provider, group: @group}},
              target: @target
            )
          }
          class="link"
        >
          View all {@total} {if @total == 1, do: "model", else: "models"}
        </button>
      </div>
      <p :if={@matching > 0} id="provider-models-count" class="p-3 text-sm text-muted">
        Showing {length(@rows)} of {@matching}
        <button
          :if={length(@rows) < @matching}
          id="provider-models-all"
          type="button"
          phx-click="model_page"
          phx-target={@target}
          class="link"
        >
          · Show all
        </button>
      </p>
    </section>
    """
  end

  defp show_options(shows, counts) do
    Enum.map(shows, fn
      "all" -> {"All", "all"}
      "enabled" -> {"Enabled", "enabled"}
      "unpriced" -> {"Unpriced · #{counts.unpriced}", "unpriced"}
      "self_hosted" -> {"Self-hosted", "self_hosted"}
    end)
  end

  defp benchmark_freshness(sources) do
    Enum.map_join(sources, "; ", fn
      %{name: name, synced_at: nil} -> "#{name}, never fetched"
      %{name: name, synced_at: at} -> "#{name}, fetched #{TimeText.display(at, :date)}"
    end)
  end

  # Under a row's quality class: what the enabled benchmark sources suggest,
  # one click to stage it, or a name match that waits on confirmation.
  attr :row, :map, required: true
  attr :disabled, :boolean, default: false
  attr :target, :any, default: nil

  defp benchmark_hint(%{row: %{benchmark: %{class: class}, class: class}} = assigns) do
    ~H"""
    <span
      id={@row.dom <> "-benchmark"}
      class="mt-1 block text-xs text-muted"
      title={benchmark_title(@row.benchmark)}
    >
      Benchmarks agree
    </span>
    """
  end

  defp benchmark_hint(%{row: %{benchmark: %{}}} = assigns) do
    ~H"""
    <button
      id={@row.dom <> "-benchmark"}
      type="button"
      phx-click={
        JS.push("stage_model",
          value: %{model: %{backend: @row.backend, model: @row.model, class: @row.benchmark.class}}
        )
      }
      disabled={@disabled}
      class="link link-hover mt-1 block text-left text-xs text-muted"
      title={benchmark_title(@row.benchmark)}
      aria-label={"Use #{@row.benchmark.label}, the class benchmarks suggest for #{@row.model}"}
    >
      Benchmarks suggest {@row.benchmark.label}
    </button>
    """
  end

  defp benchmark_hint(%{row: %{benchmark_matches: [_ | _]}} = assigns) do
    ~H"""
    <a
      id={@row.dom <> "-benchmark"}
      href="#"
      phx-click="select"
      phx-value-key={@row.key}
      phx-value-return={@row.dom <> "-benchmark"}
      phx-target={@target}
      class="link link-hover mt-1 block text-xs text-muted"
    >
      Benchmark name to confirm
    </a>
    """
  end

  defp benchmark_hint(assigns), do: ~H""

  defp benchmark_title(benchmark) do
    "#{Enum.map_join(benchmark.sources, ", ", & &1.name)} · " <>
      "#{Enum.join(benchmark.task_classes, ", ")} · " <>
      "#{benchmark.score}th percentile of #{benchmark.cohort_n || "?"} models"
  end

  @doc "Benchmark evidence for one model in Model specs, with each source's attribution."
  attr :row, :map, required: true
  attr :disabled, :boolean, default: false

  @spec benchmark_evidence(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def benchmark_evidence(assigns) do
    ~H"""
    <section
      :if={@row.benchmark || @row.benchmark_matches != []}
      id="model-specs-benchmarks"
      class="space-y-2"
      aria-labelledby="model-specs-benchmarks-title"
    >
      <h3 id="model-specs-benchmarks-title" class="text-sm font-bold">Benchmarks</h3>
      <div :if={@row.benchmark} class="space-y-2">
        <dl class="grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 text-xs">
          <dt class="text-muted">Suggests</dt>
          <dd id="model-specs-benchmark-class">{@row.benchmark.label}</dd>
          <dt class="text-muted">Percentile</dt>
          <dd class="font-mono">
            {@row.benchmark.score} of 100, among {@row.benchmark.cohort_n || "?"} models
          </dd>
          <dt class="text-muted">Measured on</dt>
          <dd>{Enum.join(@row.benchmark.task_classes, ", ")}</dd>
          <dt class="text-muted">Confidence</dt>
          <dd>{@row.benchmark.confidence}</dd>
        </dl>
        <button
          :if={@row.benchmark.class != @row.class}
          id="model-specs-benchmark-use"
          type="button"
          phx-click={
            JS.push("stage_model",
              value: %{
                model: %{backend: @row.backend, model: @row.model, class: @row.benchmark.class}
              }
            )
          }
          disabled={@disabled}
          class="btn btn-outline btn-xs"
        >
          Use {@row.benchmark.label}
        </button>
        <p :for={source <- @row.benchmark.sources} class="text-xs text-muted">
          {source.name}: {source.attribution}
        </p>
        <p class="text-xs text-muted">
          Public benchmarks suggest a class. Endpoint performance may differ. Routing uses your selection.
        </p>
      </div>
      <div :for={match <- @row.benchmark_matches} class="space-y-1 text-xs">
        <p>
          {match.source_name} lists <span class="font-mono">{match.label}</span>.
          Is it this model?
        </p>
        <button
          id={"model-specs-benchmark-match-" <> Base.url_encode64(match.source <> "/" <> match.label, padding: false)}
          type="button"
          phx-click="stage_benchmark_match"
          phx-value-source={match.source}
          phx-value-label={match.label}
          phx-value-model={@row.model}
          disabled={@disabled}
          class="btn btn-ghost btn-xs"
        >
          Confirm match
        </button>
      </div>
    </section>
    """
  end

  # ── Model specs ────────────────────────────────────────────────────────

  attr :row, :map, required: true
  attr :error, :string, default: nil
  attr :disabled, :boolean, default: false
  attr :target, :any, required: true
  slot :keep_card, doc: "the command that keeps the catalogue description"
  attr :local_forms, :map, default: %{}

  @doc """
  Model specs for one model, drawn inside the page's Model specs dialog:
  whether it is served and its quality class,
  performance measured and declared, deployment facts (self-hosted only),
  capabilities, and the bundled catalogue's read-only facts. Measured and
  declared values are tagged with where they came from. Edits stage into the
  page's draft.
  """
  @spec model_specs(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def model_specs(assigns) do
    ~H"""
    <div id="model-specs-body" class="space-y-4">
      <div id="model-specs-identity" class="min-w-0">
        <p
          :for={label <- List.wrap(@row.provider_label)}
          id="model-specs-provider-label"
          class="text-sm"
        >
          {label}
        </p>
        <p class="break-all font-mono text-sm">
          <span class="text-muted">{@row.backend} /</span> {@row.model}
        </p>
        <p class="text-sm text-muted">{@row.where}</p>
      </div>

      <p :if={@error} id="model-specs-error" role="alert" class="text-sm text-error">{@error}</p>

      <.form
        for={%{}}
        as={:model}
        id="model-specs-serving-form"
        phx-change="stage_model"
        class="space-y-2"
      >
        <h3 class="text-sm font-bold">Serving</h3>
        <input type="hidden" name="model[backend]" value={@row.backend} />
        <input type="hidden" name="model[model]" value={@row.model} />
        <Controls.toggle
          id="model-specs-enabled"
          name="model[enabled]"
          checked={@row.enabled}
          disabled={@disabled}
          label="Serve this model"
        />
        <div class="flex flex-wrap items-center justify-between gap-2 text-sm">
          <span>Quality class</span>
          <Controls.segmented
            id="model-specs-class"
            name="model[class]"
            value={@row.class}
            disabled={@disabled}
            aria-label={"Quality class of #{@row.model}"}
            options={[{"—", ""} | ProvidersModels.classes()]}
          />
        </div>
      </.form>

      <.benchmark_evidence row={@row} disabled={@disabled} />

      <.form
        for={%{}}
        as={:specs}
        id="model-specs-form"
        phx-change="stage_model_specs"
        class="space-y-4"
      >
        <input type="hidden" name="specs[backend]" value={@row.backend} />
        <input type="hidden" name="specs[model]" value={@row.model} />

        <section class="space-y-2" aria-labelledby="model-specs-performance">
          <h3 id="model-specs-performance" class="text-sm font-bold">Performance</h3>
          <.spec_value
            id="model-specs-ttft"
            label="Time to first token"
            value={@row.performance.ttft}
          />
          <.spec_value
            id="model-specs-throughput"
            label="Throughput"
            value={@row.performance.throughput}
          />
          <.spec_value
            :if={elem(@row.performance.response, 1)}
            id="model-specs-response"
            label="Response time (non-streaming)"
            value={@row.performance.response}
          />
          <details id="model-specs-declare" class="text-sm" open={@row.declared != nil}>
            <summary class="cursor-pointer text-muted">Declare performance</summary>
            <div class="mt-2 grid grid-cols-2 gap-2">
              <label class="ix-field">
                <span class="label text-xs">Time to first token (ms)</span>
                <input
                  id="model-specs-declared-ttft"
                  type="number"
                  min="0"
                  step="any"
                  name="specs[declared][ttft_ms]"
                  value={@row.declared_form["ttft_ms"]}
                  disabled={@disabled}
                  class="input input-sm w-full font-mono"
                />
              </label>
              <label class="ix-field">
                <span class="label text-xs">Throughput (tok/s)</span>
                <input
                  id="model-specs-declared-tps"
                  type="number"
                  min="0.001"
                  step="any"
                  name="specs[declared][output_tps]"
                  value={@row.declared_form["output_tps"]}
                  disabled={@disabled}
                  class="input input-sm w-full font-mono"
                />
              </label>
              <label class="ix-field col-span-2">
                <span class="label text-xs">Measured by</span>
                <input
                  id="model-specs-declared-source"
                  type="text"
                  maxlength="512"
                  name="specs[declared][source_ref]"
                  value={@row.declared_form["source_ref"]}
                  placeholder="Benchmark run, date"
                  disabled={@disabled}
                  class="input input-sm w-full"
                />
              </label>
            </div>
          </details>
          <p class="text-xs text-muted">
            Measured is the 15-minute mean of completed traffic; declared values apply until a measurement exists.
            <.link
              href={Ixway.Docs.url("providers-and-models#model-specs")}
              target="_blank"
              class="link"
            >
              Model specs
            </.link>
          </p>
        </section>

        <section class="space-y-2" aria-labelledby="model-specs-deployment">
          <h3 id="model-specs-deployment" class="text-sm font-bold">Deployment</h3>
          <%= if @row.self_hosted do %>
            <div id="model-specs-hardware" class="grid grid-cols-2 gap-2">
              <label
                :for={field <- ProvidersModels.profile_fields()}
                class={["ix-field", field == "source_ref" && "col-span-2"]}
              >
                <span class="label text-xs">{ProvidersModels.profile_label(field)}</span>
                <input
                  id={"model-specs-#{field}"}
                  type={
                    if(field in ~w(context_tokens prefill_tps decode_tps load_ms),
                      do: "number",
                      else: "text"
                    )
                  }
                  min={if(field in ~w(context_tokens prefill_tps decode_tps load_ms), do: "0")}
                  step={if(field in ~w(prefill_tps decode_tps load_ms), do: "any")}
                  name={"specs[profile][#{field}]"}
                  value={@row.profile[field]}
                  disabled={@disabled}
                  class={["input input-sm w-full", field != "source_ref" && "font-mono"]}
                />
              </label>
            </div>
            <dl class="grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 text-xs">
              <dt class="text-muted">Replica group</dt>
              <dd class="font-mono">{@row.facts.replica_group || "—"}</dd>
              <dt class="text-muted">Concurrent capacity</dt>
              <dd class="font-mono">{@row.facts.max_parallel || "—"}</dd>
              <dt class="text-muted">Location</dt>
              <dd>{@row.facts.location}</dd>
            </dl>
            <p id="model-specs-readiness" class="text-xs text-muted">{@row.readiness}</p>
            <p id="model-specs-calibration" class="text-xs text-muted">{@row.calibration}</p>
            <label :if={@row.calibrated} class="flex items-center gap-2 text-xs">
              <input type="hidden" name="specs[profile][clear_calibration]" value="" />
              <input
                id="model-specs-clear-calibration"
                type="checkbox"
                name="specs[profile][clear_calibration]"
                value="true"
                checked={@row.profile["clear_calibration"] == "true"}
                disabled={@disabled}
                class="checkbox checkbox-xs"
              /> Use manual declarations and remove the imported calibration
            </label>
          <% else %>
            <.spec_value
              id="model-specs-context"
              label="Context window"
              value={@row.performance.context}
            />
            <.spec_value
              id="model-specs-output-limit"
              label="Output limit"
              value={@row.performance.output_limit}
            />
          <% end %>
        </section>

        <section class="space-y-2" aria-labelledby="model-specs-settings">
          <h3 id="model-specs-settings" class="text-sm font-bold">Limits and Defaults</h3>
          <label class="ix-field">
            <span class="label text-xs">Max in flight</span>
            <input
              id="model-specs-max-in-flight"
              type="number"
              min="1"
              step="1"
              name="specs[settings][max_in_flight]"
              value={@row.settings["max_in_flight"]}
              placeholder="No cap"
              disabled={@disabled}
              class="input input-sm w-full font-mono"
            />
          </label>
          <p id="model-specs-in-flight" class="text-xs text-muted">
            In flight now: <span class="font-mono">{@row.in_flight}</span>
            <%= if @row.settings["max_in_flight"] != "" do %>
              of <span class="font-mono">{@row.settings["max_in_flight"]}</span>
            <% end %>
          </p>
          <label :if={@row.reasoning.efforts != []} class="ix-field">
            <span class="label text-xs">Default reasoning effort</span>
            <IxwayWeb.CoreComponents.native_picker
              id="model-specs-reasoning-effort"
              name="specs[settings][reasoning_effort]"
              disabled={@disabled}
              class="select select-sm w-full"
            >
              <option value="" selected={@row.settings["reasoning_effort"] == ""}>
                Provider default
              </option>
              <option
                :for={effort <- @row.reasoning.efforts}
                value={effort}
                selected={@row.settings["reasoning_effort"] == effort}
              >
                {effort}
              </option>
            </IxwayWeb.CoreComponents.native_picker>
          </label>
          <div :if={@row.reasoning.thinking != []} class="grid grid-cols-2 gap-2">
            <label class="ix-field">
              <span class="label text-xs">Default extended thinking</span>
              <IxwayWeb.CoreComponents.native_picker
                id="model-specs-thinking"
                name="specs[settings][thinking]"
                disabled={@disabled}
                class="select select-sm w-full"
              >
                <option value="" selected={@row.settings["thinking"] == ""}>
                  Provider default
                </option>
                <option
                  :for={type <- @row.reasoning.thinking}
                  value={type}
                  selected={@row.settings["thinking"] == type}
                >
                  {if type == "enabled", do: "On", else: "Off"}
                </option>
              </IxwayWeb.CoreComponents.native_picker>
            </label>
            <label :if={@row.settings["thinking"] == "enabled"} class="ix-field">
              <span class="label text-xs">Thinking budget (tokens)</span>
              <input
                id="model-specs-thinking-budget"
                type="number"
                min={@row.reasoning.min_budget}
                step="1"
                name="specs[settings][thinking_budget]"
                value={@row.settings["thinking_budget"]}
                disabled={@disabled}
                class="input input-sm w-full font-mono"
              />
            </label>
          </div>
          <p
            :if={@row.reasoning.efforts == [] and @row.reasoning.thinking == []}
            id="model-specs-reasoning-none"
            class="text-xs text-muted"
          >
            The catalogue lists no reasoning controls for this model.
          </p>
          <p class="text-xs text-muted">
            Requests above the cap try the next model. Request settings override defaults.
            <.link
              href={Ixway.Docs.url("providers-and-models#max-in-flight")}
              target="_blank"
              class="link"
            >Max in flight</.link>
            ·
            <.link
              href={Ixway.Docs.url("providers-and-models#reasoning-default")}
              target="_blank"
              class="link"
            >Reasoning default</.link>
          </p>
        </section>

        <section class="space-y-2" aria-labelledby="model-specs-capabilities">
          <h3 id="model-specs-capabilities" class="text-sm font-bold">Capabilities</h3>
          <input type="hidden" name="specs[capabilities][]" value="" />
          <Controls.chip_select
            id="model-specs-capabilities-pick"
            name="specs[capabilities]"
            value={@row.capabilities}
            options={@row.capability_options}
            placeholder="No capabilities declared"
            disabled={@disabled}
          />
          <p class="text-xs text-muted">{@row.capability_source}</p>
        </section>
      </.form>

      <section
        id="model-specs-catalogue"
        class="space-y-2"
        aria-labelledby="model-specs-catalogue-title"
      >
        <h3 id="model-specs-catalogue-title" class="text-sm font-bold">Catalogue</h3>
        <p :if={!@row.catalogue_facts} class="text-xs text-muted">
          This model is not in the active catalogue; the specs above are all ixway knows.
        </p>
        <div :if={@row.catalogue_facts} class="space-y-3">
          <div :for={{group, facts} <- @row.catalogue_facts.groups}>
            <p class="ix-label mb-1">{group}</p>
            <dl class="grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 text-xs">
              <%= for {key, label, text} <- facts do %>
                <dt class="text-muted">{label}</dt>
                <dd id={"model-specs-catalogue-#{key}"} class="break-words font-mono">{text}</dd>
              <% end %>
            </dl>
          </div>
          <p class="text-xs text-muted">
            Read-only, from the active catalogue. What ixway bills is under Pricing.
            <a
              :if={@row.catalogue_facts.doc_url}
              id="model-specs-doc-url"
              href={@row.catalogue_facts.doc_url}
              target="_blank"
              rel="noopener noreferrer"
              class="link"
            >Provider documentation</a>
          </p>
        </div>
      </section>

      <details :if={@row.model_card} id="model-specs-card" class="text-sm">
        <summary class="cursor-pointer text-muted">Catalogue description</summary>
        <p class="mt-2 whitespace-pre-wrap">{@row.model_card["description"]}</p>
        <p class="mt-1 break-all text-xs text-muted">Source: {@row.model_card["evidence_ref"]}</p>
        {if @row.card_importable, do: render_slot(@keep_card)}
      </details>

      <details
        :if={@row.self_hosted && @row.can_inspect_local}
        id="model-specs-qualification"
        class="space-y-2"
      >
        <summary id="model-specs-qualification-title" class="cursor-pointer text-sm font-bold">
          Local Trials (Optional)
          <span
            :if={@row.local_workflow && @row.local_workflow.protected}
            class="text-xs font-normal text-muted"
          >
            · {if @row.local_workflow.admitted, do: "Reserved on this node", else: "Admission closed"}
          </span>
        </summary>
        <.link
          href={Ixway.Docs.url("providers-and-models#local-trials")}
          target="_blank"
          class="link text-xs"
        >Local trials guide</.link>
        <.info label="About optional local trials">
          Ordinary local routing needs no trial or grant. This optional workflow checks one finite
          repository helper and requires exclusive control of the engine. Inspection reads metadata only.
        </.info>
        <button
          id="model-specs-inspect-local"
          type="button"
          phx-click="stage_local_deployment"
          phx-value-backend={@row.backend}
          phx-value-model={@row.model}
          class="btn btn-outline btn-sm"
        >
          Inspect deployment
        </button>
        <div :if={@row.local_deployment} class="space-y-2 text-xs">
          <p id="local-deployment-state">
            Observation: {@row.local_deployment.state} · {@row.local_deployment.serving}
          </p>
          <p>
            Reviewed: {if @row.local_deployment.reviewed_at, do: "Yes", else: "Pending Review"}. Automatic qualification remains closed until resource authority and task evidence pass.
          </p>
          <details>
            <summary class="cursor-pointer text-muted">Observed identity and provenance</summary>
            <dl class="mt-2 space-y-2">
              <div :for={{name, fact} <- Enum.sort(@row.local_deployment.facts)}>
                <dt class="text-muted">{String.replace(name, "_", " ")} · {fact["provenance"]}</dt>
                <dd class="break-all font-mono">{fact["value"] || "—"}</dd>
              </div>
            </dl>
          </details>
          <details>
            <summary class="cursor-pointer">Serving receipt</summary>
            <p class="break-all">Node: {@row.local_deployment.node}</p>
            <p class="break-all">Committed source: {@row.local_deployment.source_revision}</p>
            <p>
              Admission contract: {@row.local_deployment.admission_contract}. Other nodes require their own current authority; this receipt covers this node.
            </p>
          </details>
        </div>
        <p :if={is_nil(@row.local_workflow)} class="text-xs">
          Workflow status is unavailable. Refresh Model specs; missing authority keeps protected inference closed.
        </p>
        <IxwayWeb.Configure.LocalQualificationComponents.workflow
          row={@row}
          forms={@local_forms}
          target={@target}
        />
      </details>

      <p class="border-t border-base-300 pt-3 text-xs text-muted">
        Cloud models show the provider's published specs read-only; hardware fields appear only for self-hosted models.
      </p>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true

  attr :value, :any,
    required: true,
    doc:
      "`{text, source}` or `{text, source, evidence}`; source is :measured, :blended, " <>
        ":baseline, :declared, :provider or nil, and evidence a line saying how much " <>
        "was measured and how recently"

  defp spec_value(assigns) do
    assigns =
      assign(assigns,
        text: elem(assigns.value, 0),
        source: elem(assigns.value, 1),
        evidence: if(tuple_size(assigns.value) > 2, do: elem(assigns.value, 2))
      )

    ~H"""
    <div id={@id} class="text-sm">
      <div class="flex items-center justify-between gap-2">
        <span>{@label}</span>
        <span class="flex items-center gap-2">
          <span class="font-mono">{@text}</span>
          <span
            :if={@source}
            data-source={@source}
            class={[
              "badge badge-outline badge-xs",
              @source in [:measured, :blended, :baseline] && "badge-info"
            ]}
          >
            {source_label(@source)}
          </span>
        </span>
      </div>
      <p :if={@evidence} class="text-xs text-muted text-right" data-evidence>{@evidence}</p>
    </div>
    """
  end

  defp source_label(:measured), do: "live"
  defp source_label(:blended), do: "live + history"
  defp source_label(:baseline), do: "history"
  defp source_label(source), do: to_string(source)

  # ── Add-provider wizard ────────────────────────────────────────────────

  attr :wizard, :map, required: true
  attr :secrets, :list, required: true
  attr :checking, :boolean, default: false
  attr :can_price, :boolean, required: true
  attr :target, :any, required: true
  slot :save, required: true, doc: "the last step's Save, from the component that answers it"

  attr :tab, :string, required: true

  @doc "The four-step Add-provider wizard, with what Save will write beside it."
  @spec wizard(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def wizard(assigns), do: Wizard.wizard(assigns)

  @doc """
  One side of an "In / out · 1M" pair: the exact per-million rate without
  its unit, which the column header carries. `—` when there is none.
  """
  @spec rate_text(rate :: Decimal.t() | number() | nil) :: String.t()
  defdelegate rate_text(rate), to: Wizard
end
