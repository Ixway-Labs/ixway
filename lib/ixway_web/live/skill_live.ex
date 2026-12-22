defmodule IxwayWeb.SkillLive do
  @moduledoc """
  One skill in detail: what it cost, the tools it drove, the units and
  people that used it, the models its calls rode, its sessions and the
  outputs its calls produced. Read by `Ixway.Observe.SkillUsage.skill/3`
  under the same filter as `IxwayWeb.SkillsLive`, which links here.

  ## Population

  An aggregate page (`IxwayWeb.AccessPolicy`): units are named for every
  reader; people, sessions and outputs only for a reader who may see people
  (`AccessPolicy.org_people?/1`), and anyone else sees their counts. An
  output's locator, title and repository are content, shown only to a
  reader with content access, as `IxwayWeb.OutputLive.Index` withholds them.

  ## Tokens, not a bill

  Spend under the skill prices its injected text and the tool-call blocks
  that ran under it at each request's recorded tier rates. The model's own
  reasoning and replies cannot be separated per skill, so it understates
  the skill's full cost; activation spend is the narrower cost of loading it.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.FilterComponents

  alias Ixway.Observe.SkillUsage
  alias Ixway.Query.Filter
  alias IxwayWeb.{AsyncRead, Charts, Drill, Filters, ScopeLine, SkillsLive, Terms, TimeText}

  @dims [:window, :key, :model, :org_unit, :principal]
  @filter_opts [entity: :requests, default_window: :week]

  @impl true
  def mount(%{"skill" => name}, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, name <> " · Skill")
     |> assign(:reader, IxwayWeb.AccessPolicy.link_admission(socket.assigns.current_scope))
     |> assign(:admitted, MapSet.new())
     |> assign(:name, name)
     |> Filters.assign_reader_dims(@dims, :requests)
     |> assign(:filter_opts, @filter_opts)
     |> assign(:presets, Filters.org_presets())
     |> AsyncRead.init()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> Filters.assign_reader_dims(@dims, :requests)
     # The path segment names the page's subject, not a filter.
     |> then(
       &assign(
         &1,
         :filter,
         Filters.parse(Map.drop(params, ["skill"]), &1.assigns.dims, @filter_opts)
       )
     )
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
    query = Filters.to_params(params, socket.assigns.dims, @filter_opts)
    {:noreply, push_patch(socket, to: ~p"/agents/skills/#{socket.assigns.name}?#{query}")}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/agents/skills/#{socket.assigns.name}")}

  defp authorized_handle_event("refresh", _params, socket), do: {:noreply, read(socket)}

  @impl true
  def handle_async(:read, result, socket), do: {:noreply, AsyncRead.landed(result, socket)}

  defp read(socket) do
    %{filter: filter, name: name} = socket.assigns
    caller = socket.assigns.current_scope

    AsyncRead.start(socket, fn ->
      detail = SkillUsage.skill(filter, name)
      %{detail: detail, admitted: admitted(caller, detail)}
    end)
  end

  # The sessions and outputs a detail lists, narrowed to those whose page
  # admits the reader (`AccessPolicy.admitted_details/2`). Read with the detail.
  defp admitted(_caller, nil), do: MapSet.new()

  defp admitted(caller, detail) do
    refs =
      for(%{id: id} <- Map.get(detail, :sessions, []), do: {:session, id}) ++
        for %{id: id} <- Map.get(detail, :outputs, []), do: {:output, id}

    IxwayWeb.AccessPolicy.admitted_details(caller, refs)
  end

  defp ctx(reader, admitted), do: %{via: :skills, reader: reader, admitted: admitted}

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
      <.link
        id="skill-back"
        navigate={Filters.link(~p"/agents/skills", @filter, @filter_opts)}
        class="link link-hover text-sm text-muted"
      >
        ← Skills
      </.link>
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title={@name}
          scope={ScopeLine.read(@filter, nil, @read_at)}
          current_scope={@current_scope}
        >
          <:info label="About this skill">
            One skill name as harnesses loaded it, under the page's filter. Activations are the
            calls that loaded it plus slash commands that injected its text. Calls under it include
            the calls after an activation in the same turn and those of subagents spawned under it.
          </:info>
        </.page_heading>

        <AsyncRead.status id="skill" loading={@loading?} label="skill" />
      </div>

      <.filter_bar
        id="skill-filters"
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
        clear={~p"/agents/skills/#{@name}"}
        options={@options}
      />

      <AsyncRead.failed id="skill-failed" failed={@failed} label="skill" />

      <div :if={is_nil(@read_at) and !@failed} id="skill-skeleton" class="space-y-2" role="status">
        <span class="sr-only">Loading skill…</span>
        <span class="ix-skel is-label"></span>
        <span class="ix-skel"></span>
      </div>

      <div :if={@read_at && is_nil(@detail)} id="skill-empty">
        <.empty_state
          reason={Filters.empty_reason(@filter, @filter_opts)}
          title={Filters.empty_title(@filter, @filter_opts, "uses of this skill")}
        >
          <:action>
            <.link navigate={~p"/agents/skills"} class="link">See every skill →</.link>
          </:action>
        </.empty_state>
      </div>

      <div :if={@read_at && @detail} id="skill-figures" class="space-y-6">
        <div class="ix-stats">
          <%!-- drill: none — one skill's figures; the tables below list them --%>
          <.stat
            id="skill-activations"
            label="Activations"
            icon="hero-play"
            tone={:hero}
            hint={"#{delimit(@detail.skill.sessions)} sessions"}
          >
            <.metric_number value={@detail.skill.activations} />
          </.stat>
          <.stat
            id="skill-calls"
            label="Tool calls under"
            icon="hero-wrench"
            hint={"#{delimit(@detail.skill.spawned)} in subagents"}
          >
            <.metric_number value={@detail.skill.calls} />
          </.stat>
          <.stat
            id="skill-errors"
            label="Error rate"
            icon="hero-exclamation-triangle"
            tone={if(@detail.skill.errors > 0, do: :warning, else: :neutral)}
            hint={"#{delimit(@detail.skill.errors)} failed tool calls"}
          >
            {percent_of(@detail.skill.errors, @detail.skill.calls)}
          </.stat>
          <.stat
            id="skill-spend"
            label={SkillsLive.estimated_spend_label()}
            icon="hero-banknotes"
            hint={spend_hint(@detail.skill)}
            estimated
          >
            <.money
              amount={@detail.skill.usd}
              unpriced={SkillsLive.unpriced_all?(@detail.skill)}
              estimated
            />
            <:info label={"About #{String.downcase(SkillsLive.estimated_spend_label())}"}>
              Skill text and the tool calls under it, at each request's recorded tier prices. The
              model's own reasoning and replies are not split by skill. An estimate, not an invoice.
              Subscription tokens are shown as API-equivalent at catalog rates instead, never added to spend.
            </:info>
          </.stat>
          <.stat
            id="skill-people"
            label="People"
            icon="hero-user-group"
          >
            <.metric_number value={@detail.skill.people} />
          </.stat>
        </div>

        <.panel id="skill-details" title="Cost and footprint" subtitle="Under the page's filter">
          <dl class="ix-panel-body grid grid-cols-1 gap-x-6 gap-y-3 text-sm sm:grid-cols-3">
            <.fact id="skill-tokens" label="Tokens under">
              <.token_count count={@detail.skill.tokens} />
            </.fact>
            <.fact id="skill-text-tokens" label="Skill text">
              <.token_count count={@detail.skill.skill_text_tokens} /> tokens
            </.fact>
            <.fact id="skill-api-equivalent" label={IxwayWeb.Terms.measure(:api_equivalent)}>
              <.money :if={@detail.skill.api_usd} amount={@detail.skill.api_usd} estimated />
              <span :if={is_nil(@detail.skill.api_usd)} class="text-muted">None in this window</span>
            </.fact>
            <.fact id="skill-activation-spend" label="Activation spend">
              <.money
                amount={@detail.skill.activation_usd}
                unpriced={
                  SkillsLive.unpriced_all?(%{
                    usd: @detail.skill.activation_usd,
                    unpriced_tokens: @detail.skill.activation_unpriced_tokens
                  })
                }
                estimated
              />
              <span :if={@detail.skill.activation_unpriced_tokens > 0} class="text-muted">
                · {SkillsLive.unpriced_tokens_text(@detail.skill.activation_unpriced_tokens)}
              </span>
            </.fact>
            <.fact id="skill-per-activation" label="Cost per activation">
              <.money amount={per(@detail.skill.usd, @detail.skill.activations)} unit estimated />
            </.fact>
            <.fact id="skill-calls-per" label="Tool calls per activation">
              <.metric_number value={ratio(@detail.skill.calls, @detail.skill.activations)} />
            </.fact>
            <.fact id="skill-harnesses" label="Harnesses">
              {harness_list(@detail.skill.harnesses)}
            </.fact>
            <.fact id="skill-first" label="First used">{when_at(@detail.skill.first_at)}</.fact>
            <.fact id="skill-last" label="Last used">{when_at(@detail.skill.last_at)}</.fact>
            <.fact id="skill-models" label="Models">
              <span :for={model <- @detail.models} class="block">
                <span class="font-mono text-xs">{model.model || "—"}</span>
                <span class="text-muted">· {delimit(model.calls)} calls</span>
              </span>
            </.fact>
          </dl>
        </.panel>

        <.panel
          :if={@detail.timeline.days != []}
          id="skill-timeline"
          title="Over time"
          subtitle="Per UTC day"
        >
          <div class="ix-panel-body">
            <Charts.line
              id="skill-timeline-chart"
              series={line_series(@detail.timeline)}
              unit={:count}
              label="Tool calls, activations and failed tool calls per day"
            />
          </div>
        </.panel>

        <.panel id="skill-tools" title="Tools" subtitle="Calls under the skill">
          <:info label="About the tools">
            Each tool opens Composition for its calls under this skill.
          </:info>
          <p
            :if={@detail.skill.tools == []}
            id="skill-no-tools"
            class="ix-panel-body text-sm text-muted"
          >
            No tool ran under this skill in this window.
          </p>
          <.live_component
            :if={@detail.skill.tools != []}
            module={IxwayWeb.DataTable}
            id="skill-tool-table"
            page_size={5}
            rows={@detail.skill.tools}
            row_id={&"tool-#{:erlang.phash2({&1.kind, &1.server, &1.name})}"}
            row_drill={&tool_drill(&1.name, @name, @filter, @reader)}
            sort={{:calls, :desc}}
          >
            <:col :let={row} label="Tool" sort={:tool}>
              <span class="font-mono text-xs" title={row.name}>{SkillsLive.tool_name(row)}</span>
            </:col>
            <:col :let={row} label="Tool calls" sort={:calls} align="right" class="is-num">
              {delimit(row.calls)}
            </:col>
            <:col :let={row} label="Kind" sort={:kind}>{kind_label(row.kind)}</:col>
            <:col :let={row} label="Share" align="right" class="tabular-nums">
              {percent_of(row.calls, tool_calls(@detail.skill.tools))}
            </:col>
            <:col :let={row} label="Error rate" sort={:errors} align="right" class="is-num">
              <span class={row.errors > 0 && "text-warning"}>{percent_of(row.errors, row.calls)}</span>
            </:col>
            <:col :let={row} label="Sessions" sort={:sessions} align="right" class="is-num">
              {delimit(row.sessions)}
            </:col>
            <:col :let={row} label={Terms.measure(:last_activity)} sort={:last_at}>
              <span class="text-muted">{when_at(row.last_at)}</span>
            </:col>
          </.live_component>
        </.panel>

        <.panel id="skill-units" title="Units" subtitle="Units using it">
          <:info label="About units">
            The person's primary unit when the request was sent. Unplaced gathers people with no
            unit and calls nobody maps to.
          </:info>
          <.group_table
            id="skill-unit-table"
            rows={@detail.units}
            noun="Unit"
            remainder="Unplaced"
            drill={&SkillsLive.pair_path(&1, :org_unit, @filter)}
          />
        </.panel>

        <.panel :if={@people?} id="skill-people-panel" title="People" subtitle="People using it">
          <.group_table
            id="skill-person-table"
            rows={@detail.people}
            noun="Person"
            remainder={Terms.missing(:person)}
            drill={&SkillsLive.pair_path(&1, :principal, @filter)}
          />
        </.panel>

        <.panel
          id="skill-outputs-panel"
          title="Outputs"
          subtitle="Outputs of its calls"
        >
          <:info label="About outputs">
            Commits, pull requests and other outputs whose producing call ran under this skill.
            An output made elsewhere in the same session is not counted.
          </:info>
          <p
            :if={@detail.outputs == []}
            id="skill-no-outputs"
            class="ix-panel-body text-sm text-muted"
          >
            No call under this skill produced an output in this window.
          </p>
          <p
            :if={@detail.outputs != [] and !@people?}
            id="skill-outputs-hidden"
            class="ix-panel-body text-sm text-muted"
          >
            {output_kinds(@detail.skill.output_kinds)}. Outputs are listed only for readers who may
            see people.
          </p>
          <.live_component
            :if={@detail.outputs != [] and @people?}
            module={IxwayWeb.DataTable}
            id="skill-output-table"
            page_size={5}
            rows={disclose(@detail.outputs, @content?)}
            row_id={& &1.id}
            row_drill={&Drill.to({:output, &1.id}, ctx(@reader, @admitted))}
            sort={{:observed_at, :desc}}
          >
            <:col :let={row} label={Terms.measure(:time)} sort={:observed_at} field={:observed_at}>
              {when_at(row.observed_at)}
            </:col>
            <:col :let={row} label="Kind" sort={:kind}>
              <.chip value={row.kind}>{Terms.output_kind(row.kind)}</.chip>
            </:col>
            <:col :let={row} label="Output">
              <span :if={row.withheld?} class="text-muted">Withheld</span>
              <span :if={!row.withheld?} class="break-all">
                <span :if={row.title} class="block">{row.title}</span>
                <span class="font-mono text-xs text-muted">{row.locator}</span>
              </span>
            </:col>
            <:col :let={row} label="Repository" sort={:repository}>
              <span class="font-mono text-xs">{row.repository || "—"}</span>
            </:col>
            <:col :let={row} label="Confidence" sort={:confidence}>
              <.confidence_badge confidence={row.confidence} />
            </:col>
          </.live_component>
        </.panel>

        <.panel :if={@people?} id="skill-sessions" title="Sessions" subtitle="Latest first">
          <.live_component
            module={IxwayWeb.DataTable}
            id="skill-session-table"
            page_size={5}
            rows={@detail.sessions}
            row_id={& &1.id}
            row_drill={&Drill.to({:session, &1.id}, ctx(@reader, @admitted))}
            sort={{:last_at, :desc}}
          >
            <:col :let={row} label="Session" sort={:last_at} field={:last_at}>
              {when_at(row.last_at)}
            </:col>
            <:col :let={row} label="Person" sort={:person}>
              {row.person || Terms.missing(:person)}
            </:col>
            <:col :let={row} label="Harness" sort={:harness}>{harness_label(row.harness)}</:col>
            <:col :let={row} label="Activations" sort={:activations} align="right" class="is-num">
              {delimit(row.activations)}
            </:col>
            <:col :let={row} label="Tool calls" sort={:calls} align="right" class="is-num">
              {delimit(row.calls)}
            </:col>
            <:col :let={row} label="Errors" sort={:errors} align="right" class="is-num">
              {delimit(row.errors)}
            </:col>
          </.live_component>
        </.panel>

        <p :if={!@people?} id="skill-people-hidden" class="text-sm text-muted">
          People, sessions and outputs are named only for readers who may see people.
        </p>
      </div>
    </Layouts.app>
    """
  end

  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :noun, :string, required: true
  attr :remainder, :string, required: true
  attr :drill, :any, required: true

  defp group_table(assigns) do
    ~H"""
    <p :if={@rows == []} id={"#{@id}-empty"} class="ix-panel-body text-sm text-muted">
      Nothing in this window.
    </p>
    <.live_component
      :if={@rows != []}
      module={IxwayWeb.DataTable}
      id={@id}
      page_size={5}
      rows={@rows}
      row_id={&"pair-#{:erlang.phash2({&1.id, &1.skill})}"}
      row_drill={@drill}
      sort={{:calls, :desc}}
    >
      <:col :let={row} label={@noun} sort={:name}>
        {row.name || if(row.id, do: "Unnamed", else: @remainder)}
      </:col>
      <:col :let={row} label="Activations" sort={:activations} align="right" class="is-num">
        {delimit(row.activations)}
      </:col>
      <:col :let={row} label="Tool calls" sort={:calls} align="right" class="is-num">
        {delimit(row.calls)}
      </:col>
      <:col :let={row} label="Errors" sort={:errors} align="right" class="is-num">
        {delimit(row.errors)}
      </:col>
      <:col :let={row} label="Sessions" sort={:sessions} align="right" class="is-num">
        {delimit(row.sessions)}
      </:col>
      <:col :let={row} label={SkillsLive.estimated_spend_label()} sort={:usd} align="right">
        <SkillsLive.estimated_spend
          usd={row.usd}
          unpriced_tokens={row.unpriced_tokens}
          api_usd={row.api_usd}
        />
      </:col>
      <:col :let={row} label={Terms.measure(:last_activity)} sort={:last_at}>
        <span class="text-muted">{when_at(row.last_at)}</span>
      </:col>
    </.live_component>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  slot :inner_block, required: true

  defp fact(assigns) do
    ~H"""
    <div id={@id} class="min-w-0">
      <dt class="text-xs uppercase tracking-wide text-muted">{@label}</dt>
      <dd class="mt-0.5 break-words">{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  @kind_labels %{
    "mcp" => "MCP",
    "builtin" => "Built-in",
    "function" => "Function",
    "mcp_helper" => "MCP helper",
    "provider" => "Provider-hosted"
  }

  defp kind_label(kind), do: Map.get(@kind_labels, kind, kind)

  defp tool_drill(tool, skill, filter, reader),
    do:
      Drill.to(
        {:tool, tool, Filter.put(filter, {:skill, :eq, skill})},
        %{via: :skills, reader: reader}
      )

  defp tool_calls(tools), do: tools |> Enum.map(& &1.calls) |> Enum.sum()

  defp line_series(%{days: days, series: series}) do
    keys = Enum.map(days, &(Date.to_iso8601(&1) <> "T00:00:00Z"))
    Enum.map(series, &%{key: &1.name, points: Enum.zip(keys, &1.points)})
  end

  # A reader without content access keeps every row and its kind; the
  # locator, title and repository are what was said, and are withheld.
  defp disclose(rows, true), do: Enum.map(rows, &Map.put(&1, :withheld?, false))

  defp disclose(rows, false),
    do:
      Enum.map(
        rows,
        &Map.merge(&1, %{locator: nil, title: nil, repository: nil, withheld?: true})
      )

  defp output_kinds(kinds) when map_size(kinds) == 0, do: "None"

  defp output_kinds(kinds) do
    kinds
    |> Enum.sort_by(&{-elem(&1, 1), elem(&1, 0)})
    |> Enum.map_join(" · ", fn {kind, n} -> "#{delimit(n)} #{Terms.output_kind(kind, n)}" end)
  end

  defp per(nil, _count), do: nil
  defp per(_usd, 0), do: nil
  defp per(usd, count), do: Decimal.div(usd, count)

  defp ratio(_part, 0), do: nil
  defp ratio(part, whole), do: part / whole

  defp spend_hint(%{unpriced_tokens: 0}), do: "Estimated"
  defp spend_hint(%{unpriced_tokens: tokens}), do: SkillsLive.unpriced_tokens_text(tokens)

  defp harness_list([]), do: "—"
  defp harness_list(harnesses), do: Enum.map_join(harnesses, ", ", &harness_label/1)

  defp harness_label(nil), do: "Other"
  defp harness_label("other"), do: "Other"
  defp harness_label(harness), do: IxwayWeb.Terms.label(:harness, harness)

  defp when_at(nil), do: "—"
  defp when_at(at), do: TimeText.display(at, :short)
end
