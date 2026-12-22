defmodule IxwayWeb.SkillsLive do
  @moduledoc """
  The skills the organization's agents used: which ones, how often they were
  loaded, what they cost, which tools they drove, which units and people
  used them, and the outputs their calls produced. Each skill opens on
  `IxwayWeb.SkillLive`. A tab of Organization › Observe › Agents beside
  Composition, MCP servers and Network.

  Read by `Ixway.Observe.SkillUsage` from what derivation already stores
  (ADR-0289). Skills are recognized from activation markers: Claude Code's
  `Skill` tool (or another tool in `classify.skill_tools`), a call that reads
  `skills/<name>/SKILL.md`, a typed slash command that injected skill text
  (`Ixway.Observe.SkillText`), and the skill text a harness injects. A skill
  loaded some other way is not seen, so an empty page does not mean none ran.

  ## Population

  An aggregate read (`IxwayWeb.AccessPolicy`): skills and units are named;
  people are named only for a reader who may see people
  (`IxwayWeb.Filters.assign_reader_dims/3`), and anyone else gets their
  count. Calls are placed by the
  request that first carried them, so the window, key, model, person and
  unit narrow calls exactly as they narrow requests.

  ## Tokens, not a bill

  "Tokens under" is the skill's injected instructions plus the tool-call
  blocks that ran under it. The model's own reasoning and replies cannot be
  separated per skill, so it understates the skill's full cost. Estimated
  spend prices those tokens at each request's recorded tier rates
  (`Ixway.Observe.Composition.invocation_charges/2`); tokens with no
  recorded price stay unpriced, never $0.

  ## Reading the table

  The chart's measure (tokens, spend, activations, people) is an assign like
  sort, never the URL: it changes how the same rows are drawn, not which.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.FilterComponents

  alias Ixway.Observe.SkillUsage
  alias Ixway.Query.Filter
  alias IxwayWeb.{AsyncRead, Charts, Controls, Filters, ScopeLine, Terms, TimeText}

  @dims [:window, :key, :model, :org_unit, :principal]
  @filter_opts [entity: :requests, default_window: :week]

  @metrics %{
    "tokens" => :tokens,
    "usd" => :usd,
    "activations" => :activations,
    "people" => :people
  }

  @doc "The page's allowlist and codec options, for the tab strip and Ask."
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, @filter_opts}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Skills")
     |> Filters.assign_reader_dims(@dims, :requests)
     |> assign(:filter_opts, @filter_opts)
     |> assign(:presets, Filters.org_presets())
     |> assign(:metric, :tokens)
     |> AsyncRead.init()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> Filters.assign_reader_dims(@dims, :requests)
     |> then(&assign(&1, :filter, Filters.parse(params, &1.assigns.dims, @filter_opts)))
     |> assign(:via, Filters.via(params))
     |> read()}
  end

  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end

  defp authorized_handle_event("filter", params, socket) do
    {:noreply,
     push_patch(socket,
       to: ~p"/agents/skills?#{Filters.to_params(params, socket.assigns.dims, @filter_opts)}"
     )}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/agents/skills")}

  defp authorized_handle_event("refresh", _params, socket), do: {:noreply, read(socket)}

  defp authorized_handle_event("metric", %{"metric" => metric}, socket),
    do: {:noreply, assign(socket, :metric, Map.get(@metrics, metric, :tokens))}

  @impl true
  def handle_async(:read, result, socket), do: {:noreply, AsyncRead.landed(result, socket)}

  defp read(socket) do
    filter = socket.assigns.filter
    AsyncRead.start(socket, fn -> %{report: SkillUsage.report(filter)} end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:skills}
      filter={@filter}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title="Skills"
          scope={scope_line(@filter, @read_at, assigns[:report])}
          ask={%{page: "Skills", window: Filters.window_short(@filter)}}
          current_scope={@current_scope}
          views={@saved_views}
        >
          <:info label="About skills">
            The skills agents loaded, recognized from the Skill tool, SKILL.md reads and injected
            skill text. A skill loaded another way is not seen.
          </:info>
        </.page_heading>

        <AsyncRead.status id="skills" loading={@loading?} label="skill usage" />
      </div>
      <Layouts.page_tabs active={:skills} filter={@filter} current_scope={@current_scope} />

      <.filter_bar
        id="skills-filters"
        primary={[:key, :principal, :org_unit]}
        dims={@dims}
        filter={@filter}
        opts={@filter_opts}
        options={@options}
        presets={@presets}
      />

      <.scope_banner
        filter={@filter}
        opts={@filter_opts}
        via={@via}
        clear={~p"/agents/skills"}
        options={@options}
      />

      <AsyncRead.failed id="skills-failed" failed={@failed} label="skill usage" />

      <div :if={is_nil(@read_at) and !@failed} id="skills-skeleton" class="space-y-2" role="status">
        <span class="sr-only">Loading skill usage…</span>
        <span class="ix-skel is-label"></span>
        <span class="ix-skel"></span>
        <span class="ix-skel"></span>
      </div>
      <div :if={@read_at && @loading?} class="ix-pending-bar" role="status">
        <span class="sr-only">Refreshing</span>
      </div>

      <div :if={@read_at && @report.skills == []} id="skills-empty">
        <.empty_state reason={empty_reason(@filter)} title={empty_title(@filter, "skills")}>
          <:action>
            <.link navigate={~p"/agents/composition"} class="link">See every tool's tokens →</.link>
          </:action>
        </.empty_state>
      </div>

      <div :if={@read_at && @report.skills != []} id="skills-figures" class="space-y-6">
        <div class="ix-stats">
          <%!-- drill: none — the skill table below lists these figures --%>
          <.stat
            id="skills-tokens"
            label={Terms.measure(:attributed_tokens)}
            icon="hero-cube-transparent"
            tone={:hero}
            hint={tokens_hint(@report.totals)}
          >
            <.token_count count={@report.totals.tokens} compact />
            <:info label="About tokens under skills">
              The skill's injected text plus the tool-call blocks that ran under it. The model's own
              reasoning and replies cannot be split by skill, so this understates the full cost.
            </:info>
          </.stat>
          <.stat
            id="skills-activations"
            label="Activations"
            icon="hero-play"
            hint={"#{delimit(@report.totals.calls)} tool calls"}
          >
            <.metric_number value={@report.totals.activations} />
            <:info label="About activations">
              Starts of a skill: tool calls that loaded it, plus slash commands that injected its text,
              counted once if both. Built-in commands such as /clear never count. Tool calls under a
              skill also include later calls in the turn and in spawned subagents.
            </:info>
          </.stat>
          <.stat
            id="skills-spend"
            label={estimated_spend_label()}
            icon="hero-banknotes"
            hint={spend_hint(@report.totals)}
            estimated
          >
            <.money
              amount={@report.totals.usd}
              unpriced={unpriced_all?(@report.totals)}
              estimated
            />
            <:info label={"About #{String.downcase(estimated_spend_label())}"}>
              Skill text and tool calls under a skill, at each request's recorded prices; model
              reasoning is not split by skill. An estimate, not an invoice. Subscription tokens appear
              as API-equivalent at catalog rates, never added to spend.
            </:info>
          </.stat>
          <.stat
            id="skills-errors"
            label="Error rate"
            icon="hero-exclamation-triangle"
            tone={if(@report.totals.errors > 0, do: :warning, else: :neutral)}
            hint={failed_hint(@report.totals.errors)}
          >
            {percent_of(@report.totals.errors, @report.totals.calls)}
            <:info label="About errors">
              Tool calls under a skill whose result the harness marked as an error.
            </:info>
          </.stat>
          <.stat
            id="skills-people"
            label="People"
            icon="hero-user-group"
            hint={units_hint(@report.totals.units)}
          >
            <.metric_number value={@report.totals.people} />
            <:info label="About people">
              Distinct people the calls' requests resolve to. Calls nobody maps to are not counted.
            </:info>
          </.stat>
        </div>

        <.panel
          id="skills-panel"
          viz="skills-viz"
          title="Skills"
          subtitle={"#{metric_label(@metric)} by skill · period"}
        >
          <:actions>
            <form id="skills-metric-form" phx-change="metric">
              <Controls.segmented
                id="skills-metric"
                name="metric"
                value={@metric}
                options={[
                  {"Tokens", :tokens},
                  {"Spend", :usd},
                  {"Activations", :activations},
                  {"People", :people}
                ]}
                aria-label="Chart measure"
              />
            </form>
          </:actions>
          <:info label="About the skill table">
            One row per skill name; open one for its tools, units, people, sessions and outputs.
            Tools are the calls that ran under a skill other than its loading calls. Spend covers
            the skill's text and tool calls only.
          </:info>
          <.viz panel_toggle id="skills-viz">
            <:chart>
              <Charts.bar
                id="skills-chart"
                rows={bars(@report.skills, @metric, @filter)}
                unit={metric_unit(@metric)}
                label={"#{metric_label(@metric)} by skill"}
                estimated={@metric == :usd}
              />
            </:chart>
            <:table>
              <.skills_table rows={@report.skills} filter={@filter} />
            </:table>
          </.viz>
        </.panel>

        <.panel
          :if={@report.timeline.days != []}
          id="skills-timeline"
          title="Activations over time"
          subtitle="Per UTC day, by skill"
        >
          <:info label="About activations over time">
            Loading calls and slash-command starts of each skill, placed by the request that carried
            them. The five most used skills are drawn on their own; the rest are summed.
          </:info>
          <div class="ix-panel-body">
            <Charts.stacked
              id="skills-timeline-chart"
              x={Enum.map(@report.timeline.days, &Date.to_iso8601/1)}
              series={timeline_series(@report.timeline)}
              unit={:count}
              label="Skill activations per day"
            />
          </div>
        </.panel>

        <.panel id="skills-units" title="By unit" subtitle="One row per unit and skill">
          <:info label="About units">
            The unit is the person's primary unit when the request was sent. Unplaced gathers
            people with no unit and calls nobody maps to. A row opens the skill for that unit.
          </:info>
          <.groups_table
            id="skills-unit-table"
            rows={@report.units}
            noun="Unit"
            remainder="Unplaced"
            drill={&pair_path(&1, :org_unit, @filter)}
          />
        </.panel>

        <.panel
          :if={@people?}
          id="skills-people-panel"
          title="By person"
          subtitle="One row per person and skill"
        >
          <:info label="About people">
            People the calls' requests resolve to. Unattributed gathers calls nobody maps to. A
            row opens the skill for that person.
          </:info>
          <.groups_table
            id="skills-person-table"
            rows={@report.people}
            noun="Person"
            remainder={Terms.missing(:person)}
            drill={&pair_path(&1, :principal, @filter)}
          />
        </.panel>
        <p :if={!@people?} id="skills-people-hidden" class="text-sm text-muted">
          People are named only for readers who may see people.
        </p>
      </div>
    </Layouts.app>
    """
  end

  attr :rows, :list, required: true
  attr :filter, :any, required: true

  defp skills_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="skills-table"
      rows={@rows}
      row_id={&"skill-#{:erlang.phash2(&1.name)}"}
      row_drill={&skill_path(&1.name, @filter)}
      sort={{:tokens, :desc}}
    >
      <:col :let={row} label="Skill" sort={:name}>
        <span class="break-all font-mono text-xs font-medium">{row.name}</span>
        <span class="block text-xs text-muted">{harnesses(row.harnesses)}</span>
      </:col>
      <:col :let={row} label="Activations" sort={:activations} align="right" class="is-num">
        {delimit(row.activations)}
      </:col>
      <:col :let={row} label="Tool calls" sort={:calls} align="right" class="is-num">
        <span title={"#{row.follow_ons} in the same turn · #{row.spawned} in spawned subagents"}>
          {delimit(row.calls)}
        </span>
      </:col>
      <:col :let={row} label="Error rate" sort={:errors} align="right" class="is-num">
        <span class={row.errors > 0 && "text-warning"}>{percent_of(row.errors, row.calls)}</span>
      </:col>
      <:col :let={row} label="Top tools">
        <.counted_list items={Enum.map(row.tools, &{tool_name(&1), &1.calls})} />
      </:col>
      <:col :let={row} label="Sessions" sort={:sessions} align="right" class="is-num">
        {delimit(row.sessions)}
      </:col>
      <:col :let={row} label="People" sort={:people} align="right" class="is-num">
        {delimit(row.people)}
        <span :if={row.units > 0} class="block text-xs text-muted">
          {units_hint(row.units)}
        </span>
      </:col>
      <:col :let={row} label={estimated_spend_label()} sort={:usd} align="right">
        <.estimated_spend usd={row.usd} unpriced_tokens={row.unpriced_tokens} api_usd={row.api_usd} />
      </:col>
      <:col :let={row} label="Tokens under" sort={:tokens} align="right">
        <.token_count count={row.tokens} />
      </:col>
      <:col :let={row} label="Outputs" sort={:outputs} align="right" class="is-num">
        <span title={output_kinds(row.output_kinds)}>{delimit(row.outputs)}</span>
      </:col>
      <:col :let={row} label={Terms.measure(:last_activity)} sort={:last_at}>
        <span class="text-muted">{last_used(row.last_at)}</span>
      </:col>
    </.live_component>
    """
  end

  attr :usd, :any, required: true, doc: "the priced estimate, or nil"
  attr :unpriced_tokens, :integer, required: true
  attr :api_usd, :any, default: nil, doc: "a subscription's API equivalent, or nil"

  @doc """
  A skill's estimated spend as a table cell: the estimate drawn dashed,
  `UNPRICED` when its tokens have no price at all, and its unpriced tokens on
  a line beneath in `unpriced_tokens_text/1`'s words, whether the figure is a
  priced subtotal or `UNPRICED` (the reader counts tokens, not requests, so
  the request-counting `+N` badge would misname them).
  """
  @spec estimated_spend(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def estimated_spend(assigns) do
    ~H"""
    <.money
      amount={@usd}
      unpriced={unpriced_all?(%{usd: @usd, unpriced_tokens: @unpriced_tokens})}
      estimated
    />
    <span :if={@unpriced_tokens > 0} class="block text-xs text-muted">
      {unpriced_tokens_text(@unpriced_tokens)}
    </span>
    <.api_equivalent amount={@api_usd} />
    """
  end

  @doc """
  The one name for the estimate behind every skill figure; Composition's
  activation panel uses the same words.
  """
  @spec estimated_spend_label() :: String.t()
  def estimated_spend_label, do: "Estimated #{String.downcase(IxwayWeb.Terms.measure(:spend))}"

  @doc """
  The one wording for the tokens a skill estimate leaves out, beside the
  figure in the skill tables, the spend tile's hint and the activation fact.
  A count of tokens, so it is never the request-counting `+N` badge.
  """
  @spec unpriced_tokens_text(tokens :: non_neg_integer()) :: String.t()
  def unpriced_tokens_text(1), do: "1 unpriced token"
  def unpriced_tokens_text(tokens), do: "#{delimit(tokens)} unpriced tokens"

  @doc "True when usage is known and none of it is priced: the `UNPRICED` state."
  @spec unpriced_all?(totals :: map()) :: boolean()
  def unpriced_all?(%{usd: nil, unpriced_tokens: tokens}) when tokens > 0, do: true
  def unpriced_all?(_totals), do: false

  attr :amount, :any, required: true, doc: "a subscription's API equivalent, or nil"

  @doc """
  What subscription tokens would cost at API catalog rates, beneath a spend
  figure it is never added to. Nothing when there is none.
  """
  @spec api_equivalent(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def api_equivalent(assigns) do
    ~H"""
    <span
      :if={@amount}
      class="block text-xs text-muted"
      title="Subscription tokens at API catalog rates: an illustration, not billed spend"
    >
      {IxwayWeb.Terms.measure(:api_equivalent)} <.money amount={@amount} estimated />
    </span>
    """
  end

  attr :items, :list, required: true, doc: "`{label, count}` pairs, busiest first"
  attr :shown, :integer, default: 3

  @doc """
  A one-line list of names with counts, cut to `shown` with the rest
  counted. A table row has a fixed height, so it never wraps; the full list
  is the title.
  """
  @spec counted_list(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def counted_list(assigns) do
    ~H"""
    <span :if={@items == []} class="text-base-content/30">—</span>
    <span
      :if={@items != []}
      class="block max-w-xs truncate font-mono text-xs"
      title={Enum.map_join(@items, ", ", fn {label, n} -> "#{label} ×#{n}" end)}
    >
      <%= for {{label, n}, index} <- Enum.with_index(Enum.take(@items, @shown)) do %>
        <span :if={index > 0} class="text-muted">·</span>
        {label} <span class="text-muted">×{delimit(n)}</span>
      <% end %>
      <span :if={length(@items) > @shown} class="text-muted">
        · +{length(@items) - @shown}
      </span>
    </span>
    """
  end

  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :noun, :string, required: true
  attr :remainder, :string, required: true
  attr :drill, :any, required: true

  defp groups_table(assigns) do
    ~H"""
    <p :if={@rows == []} id={"#{@id}-empty"} class="ix-panel-body text-sm text-muted">
      Nothing in this window.
    </p>
    <.live_component
      :if={@rows != []}
      module={IxwayWeb.DataTable}
      id={@id}
      rows={@rows}
      row_id={&"pair-#{:erlang.phash2({&1.id, &1.skill})}"}
      row_drill={@drill}
      sort={{:calls, :desc}}
    >
      <:col :let={row} label={@noun} sort={:name}>
        {row.name || if(row.id, do: "Unnamed", else: @remainder)}
      </:col>
      <:col :let={row} label="Skill" sort={:skill}>
        <span class="break-all font-mono text-xs" title={row.skill}>{row.skill}</span>
      </:col>
      <:col :let={row} label="Activations" sort={:activations} align="right" class="is-num">
        {delimit(row.activations)}
      </:col>
      <:col :let={row} label="Tool calls" sort={:calls} align="right" class="is-num">
        {delimit(row.calls)}
      </:col>
      <:col :let={row} label="Sessions" sort={:sessions} align="right" class="is-num">
        {delimit(row.sessions)}
      </:col>
      <:col :let={row} label={estimated_spend_label()} sort={:usd} align="right">
        <.estimated_spend usd={row.usd} unpriced_tokens={row.unpriced_tokens} api_usd={row.api_usd} />
      </:col>
      <:col :let={row} label={Terms.measure(:last_activity)} sort={:last_at}>
        <span class="text-muted">{last_used(row.last_at)}</span>
      </:col>
    </.live_component>
    """
  end

  @doc """
  A unit or person row's skill page, narrowed to that unit or person (`dim`
  is `:org_unit` or `:principal`). The remainder has no id to narrow by, so
  it opens the skill as filtered.
  """
  @spec pair_path(row :: map(), dim :: :org_unit | :principal, Filter.t()) ::
          String.t()
  def pair_path(%{id: nil, skill: skill}, _dim, filter), do: skill_path(skill, filter)

  def pair_path(%{id: id, skill: skill}, dim, filter),
    do: skill_path(skill, Filter.put(filter, {dim, :eq, id}))

  @doc "A skill's page under the same filter."
  @spec skill_path(name :: String.t(), Filter.t()) :: String.t()
  def skill_path(name, filter),
    do: Filters.link(~p"/agents/skills/#{name}", filter, @filter_opts)

  @doc false
  @spec tool_name(row :: %{required(:tool) => String.t(), optional(atom()) => term()}) ::
          String.t()
  def tool_name(%{server_label: label, tool: tool}) when is_binary(label),
    do: "#{label} › #{tool}"

  def tool_name(%{tool: tool}), do: tool

  defp bars(rows, metric, filter) do
    Enum.map(rows, fn row ->
      %{label: row.name, value: metric_value(row, metric), drill: skill_path(row.name, filter)}
    end)
  end

  defp metric_value(%{usd: nil}, :usd), do: nil
  defp metric_value(%{usd: usd}, :usd), do: Decimal.to_float(usd)
  defp metric_value(row, metric), do: Map.fetch!(row, metric)

  defp metric_unit(:usd), do: :usd
  defp metric_unit(:tokens), do: :tokens
  defp metric_unit(_count), do: :count

  defp metric_label(:tokens), do: "Tokens"
  defp metric_label(:usd), do: estimated_spend_label()
  defp metric_label(:activations), do: "Activations"
  defp metric_label(:people), do: "People"

  defp timeline_series(%{days: days, series: series}) do
    keys = Enum.map(days, &Date.to_iso8601/1)

    Enum.map(series, fn %{name: name, points: points} ->
      %{key: series_name(name), points: Enum.zip(keys, points)}
    end)
  end

  defp series_name(:other), do: "Other skills"
  defp series_name(name), do: name

  defp output_kinds(kinds) when map_size(kinds) == 0, do: "No outputs"

  defp output_kinds(kinds),
    do:
      kinds
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(", ", fn {k, n} -> "#{delimit(n)} #{k}" end)

  defp scope_line(filter, nil, _report), do: ScopeLine.read(filter, nil, nil)

  defp scope_line(filter, read_at, report),
    do: ScopeLine.read(filter, {report.totals.skills, "skill"}, read_at)

  defp failed_hint(1), do: "1 failed tool call"
  defp failed_hint(count), do: "#{delimit(count)} failed tool calls"

  # What share of everything attributed (Composition's total) ran under a skill.
  defp tokens_hint(%{tokens: tokens, attributed_tokens: attributed}) do
    case percent_of(tokens, attributed) do
      "—" -> nil
      share -> share <> " of attributed"
    end
  end

  defp units_hint(1), do: "1 unit"
  defp units_hint(count), do: "#{delimit(count)} units"

  defp spend_hint(%{api_usd: %Decimal{} = usd}),
    do: "#{IxwayWeb.Terms.measure(:api_equivalent)} #{IxwayWeb.Metric.money(usd)}"

  defp spend_hint(%{unpriced_tokens: 0, activation_usd: nil}), do: "Estimated"

  defp spend_hint(%{unpriced_tokens: 0, activation_usd: usd}),
    do: "#{IxwayWeb.Metric.money(usd)} loading skills"

  defp spend_hint(%{unpriced_tokens: tokens}), do: unpriced_tokens_text(tokens)

  defp harnesses([]), do: "—"

  defp harnesses(list),
    do: Enum.map_join(list, ", ", &IxwayWeb.Terms.label(:harness, &1))

  defp last_used(nil), do: "—"
  defp last_used(at), do: TimeText.display(at, :short)

  # Why the table is empty, and its title (`IxwayWeb.Filters.empty_reason/2`).
  defp empty_reason(filter), do: Filters.empty_reason(filter, @filter_opts)
  defp empty_title(filter, noun), do: Filters.empty_title(filter, @filter_opts, noun)
end
