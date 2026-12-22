defmodule IxwayWeb.CacheLive do
  @moduledoc """
  Cache reporting coverage, provider reads and writes, and recorded charges.

  Rows follow the serving backend and model, with the ingress dialect shown
  separately: a Codex Responses request can be translated to another provider.
  Subscription traffic keeps its usage and unallocated billed cost; a separate
  read-side API-equivalent token comparison appears below its cache activity.

  Written for the reader who pays for the cache rather than the one who
  configured it: the stored dialect and cost-basis tokens render as the
  names a FinOps reader knows ("OpenAI Responses", "Route price"), the
  controls' status is said in terms of what they do, and the page says where
  the money is shown rather than only what its figures are not.

  The report is read off the mount (`IxwayWeb.AsyncRead`): a filter change
  or a refresh no longer blocks the page, and the figures render once a read
  has landed. The cache controls are configuration, read on every patch.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.ExploreLink, only: [explore_link: 1]
  import IxwayWeb.FilterComponents

  alias Ixway.Observe.{CacheEconomics, SubscriptionValue}
  alias Ixway.Operator.Settings
  alias Ixway.PromptCache
  alias Ixway.PromptCache.Quality
  alias Ixway.Query.Filter
  alias IxwayWeb.{AsyncRead, Drill, ExploreLink, Filters, Metric, ScopeLine, Terms}

  @dims [
          :window,
          :backend,
          :model,
          :key,
          :dialect,
          :application,
          :workflow,
          :workflow_version
        ] ++ [:work_repository]
  @filter_opts [entity: :requests, default_window: :week]

  @doc """
  The page's allowlist and codec options, for a reader that parses its URL
  the way it does — the tab strip, which carries into this page only what
  it reads (`IxwayWeb.Layouts.page_tabs/1`).
  """
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, @filter_opts}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Prompt cache")
     |> Filters.assign_reader_dims(@dims, :requests)
     |> assign(:filter_opts, @filter_opts)
     |> assign(:presets, Filters.money_presets())
     |> AsyncRead.init()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> Filters.assign_reader_dims(@dims, :requests)
     |> then(&assign(&1, :filter, Filters.parse(params, &1.assigns.dims, @filter_opts)))
     |> assign(:via, Filters.via(params))
     |> assign(controls())
     |> read()}
  end

  defp authorized_handle_event("filter", params, socket) do
    {:noreply,
     push_patch(socket,
       to: ~p"/cache?#{Filters.to_params(params, socket.assigns.dims, @filter_opts)}"
     )}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/cache")}

  defp authorized_handle_event("refresh", _params, socket), do: {:noreply, read(socket)}

  @impl true
  def handle_async(:read, result, socket), do: {:noreply, AsyncRead.landed(result, socket)}

  defp read(socket) do
    filter = socket.assigns.filter
    AsyncRead.start(socket, fn -> figures(filter) end)
  end

  defp figures(filter) do
    rows = CacheEconomics.report(filter)
    subscription_rows = SubscriptionValue.report(filter)

    # A row whose estimate is unknown is left out of the total, never added as zero.
    subscription_estimate =
      subscription_rows
      |> Enum.map(& &1.estimated_usd)
      |> sum_known(&Decimal.add/2)

    %{
      rows: rows,
      subscription_rows: subscription_rows,
      subscription_estimate: subscription_estimate,
      subscription_requests: Enum.sum_by(subscription_rows, & &1.requests),
      subscription_eligible: Enum.sum_by(subscription_rows, & &1.eligible),
      subscription_priced: Enum.sum_by(subscription_rows, & &1.priced_requests),
      subscription_cache_reported: Enum.sum_by(subscription_rows, & &1.cache_reported),
      requests: Enum.sum_by(rows, & &1.requests),
      observed: Enum.sum_by(rows, & &1.observed),
      hits: Enum.sum_by(rows, & &1.hits),
      read_tokens: rows |> Enum.map(&count(&1.read_tokens)) |> sum_known(&Kernel.+/2),
      write_tokens: rows |> Enum.map(&row_writes/1) |> sum_known(&Kernel.+/2),
      cache_usd:
        rows
        |> Enum.flat_map(&[priced_amount(&1, &1.read_usd), priced_amount(&1, write_usd(&1))])
        |> sum_known(&Decimal.add/2),
      explicit_marked: Enum.sum_by(rows, & &1.explicit_marked),
      explicit_skipped: Enum.sum_by(rows, & &1.explicit_skipped),
      unpriced: Enum.sum_by(rows, & &1.unpriced)
    }
  end

  # What ixway is configured to do to a request — read from the settings
  # cache, not the ledger, so it renders before any figure has landed.
  defp controls do
    [
      placement_requested: Settings.value!("prompt_cache.enabled"),
      placement_active: PromptCache.enabled?(),
      placement_evidence:
        Quality.accepted?(%{
          "provider" => "anthropic",
          "mode" => Settings.value!("prompt_cache.anthropic_mode"),
          "ttl" => Settings.value!("prompt_cache.anthropic_ttl")
        }),
      anthropic_mode: Settings.value!("prompt_cache.anthropic_mode"),
      anthropic_ttl: Settings.value!("prompt_cache.anthropic_ttl"),
      openai_key_requested: Settings.value!("prompt_cache.openai_key_enabled"),
      openai_key_active:
        Settings.value!("prompt_cache.openai_key_enabled") and PromptCache.enabled?(:responses),
      openai_explicit_requested: Settings.value!("prompt_cache.openai_explicit_enabled"),
      openai_explicit_active: PromptCache.explicit_enabled?(),
      provider_limit: Settings.value!("prompt_cache.provider_limit")
    ]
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
      active={:cache}
      filter={@filter}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title="Prompt cache"
          scope={ScopeLine.read(@filter, {assigns[:requests], "request"}, @read_at)}
          ask={%{page: "Prompt cache", window: Filters.window_short(@filter)}}
          current_scope={@current_scope}
          views={@saved_views}
        >
          <:info label="About prompt cache">
            Provider-reported reads and writes, by serving backend and model. A cache read is
            cheaper input, not a calculated saving.
          </:info>
        </.page_heading>
        <AsyncRead.status id="cache" loading={@loading?} label="the cache report" />
      </div>
      <Layouts.page_tabs active={:cache} filter={@filter} />

      <.filter_bar
        primary={[:model, :backend, :application, :workflow]}
        id="cache-filters"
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
        clear={~p"/cache"}
        options={@options}
      />

      <AsyncRead.failed id="cache-failed" failed={@failed} label="the cache report" />

      <%!--
        Figures wait on a landed read, not on `@loading?`: a refresh keeps the
        last answer on screen, and only a page that has read nothing shows
        nothing.
      --%>
      <div :if={is_nil(@read_at) and !@failed} id="cache-skeleton" class="space-y-2" role="status">
        <span class="sr-only">Loading the cache report…</span>
        <span class="ix-skel is-label"></span>
        <span class="ix-skel"></span>
        <span class="ix-skel"></span>
      </div>
      <div :if={@read_at && @loading?} class="ix-pending-bar" role="status">
        <span class="sr-only">Refreshing</span>
      </div>

      <%!--
        The headline row, from figures the page already reads. The report holds
        no Input total, so there is no cache-read share of Input here: the hero
        is the tokens read from the cache, its hint the share of requests that
        read it.
      --%>
      <div :if={@read_at} class="ix-stats">
        <%!-- drill: none — a total over the by-backend panel beneath --%>
        <.stat
          id="cache-read-total"
          label={Terms.measure(:cache_read)}
          icon="hero-arrow-down-on-square-stack"
          tone={:hero}
          hint={read_hint(@hits, @requests)}
        >
          <.token_count count={@read_tokens} compact />
          <:info label="About cache read">{Terms.measure_definition(:cache_read)}</:info>
        </.stat>
        <%!-- drill: none — a total over the by-backend panel beneath --%>
        <.stat id="cache-write-total" label={Terms.measure(:cache_write)} icon="hero-pencil-square">
          <.token_count count={@write_tokens} compact />
          <:info label="About cache write">{Terms.measure_definition(:cache_write)}</:info>
        </.stat>
        <%!-- drill: none — a total over the by-backend panel beneath --%>
        <.stat id="cache-spend-total" label="Spend on cache" icon="hero-banknotes">
          <.money compact amount={@cache_usd} />
          <:info label="About spend on cache">
            What cache reads and writes cost on the priced requests. Unpriced requests are left out,
            not counted as zero.
          </:info>
        </.stat>
        <%!-- drill: none — a coverage share of the request count --%>
        <.stat
          id="cache-coverage"
          label="Reported cache use"
          icon="hero-clipboard-document-check"
          hint={"#{delimit(@observed)} of #{delimit(@requests)} requests"}
        >
          {percent_of(@observed, @requests)}
          <:info label="About reported cache use">
            Requests whose provider reported cache fields at all. A request that reported none is
            not a measured zero.
          </:info>
        </.stat>
      </div>

      <.panel
        :if={@read_at}
        viz={if @rows != [], do: "cache-activity-viz"}
        id="cache-economics"
        title="Cache activity and spend"
        subtitle={"By backend · #{Filters.window_short(@filter)}"}
      >
        <:info label="About cache activity">
          Tokens are what the provider reported; spend is what they cost on each priced request.
          Subscription traffic has no per-request price: it is a fee.
        </:info>
        <:info :if={@explicit_marked + @explicit_skipped > 0} label="About ixway's cache choices">
          <span id="cache-explicit-decisions">
            Ixway marked {delimit(@explicit_marked)} OpenAI requests for caching and left {delimit(
              @explicit_skipped
            )} uncached. These are its choices, not savings; compare reported reads and spend.
          </span>
        </:info>
        <:actions>
          <.explore_link
            id="cache-explore"
            filter={@filter}
            spec={
              ExploreLink.spec(
                @filter,
                ["backend", "model"],
                [
                  %{"count" => true},
                  %{"sum" => "cache_read_tokens"},
                  %{"sum" => "cache_write_tokens"},
                  %{"sum" => "cost_usd"}
                ],
                %{"order_by" => [%{"sum_cost_usd" => "desc"}]}
              )
            }
          />
        </:actions>
        <.fact_list id="cache-facts" class="px-4 pt-3">
          <:item label="Requests with a cache read">{delimit(@hits)}</:item>
          <:item label="Unpriced requests">{delimit(@unpriced)}</:item>
        </.fact_list>
        <.viz :if={@rows != []} panel_toggle id="cache-activity-viz" title="Cache tokens by backend">
          <:chart>
            <div id="cache-activity-chart" class="space-y-3 p-4">
              <div :for={total <- backend_totals(@rows)} class="flex items-center gap-2">
                <.tier_bar
                  id={"cache-tiers-#{dom_id(total.backend)}"}
                  class="flex-1"
                  heading={total.backend}
                  cache_read={total.read}
                  cache_write={total.write}
                  label={"#{Terms.measure(:cache_read)} and #{Terms.measure(:cache_write)}, #{total.backend}"}
                />
                <.drill
                  :if={backend_href(@filter, total.backend)}
                  id={"cache-tiers-#{dom_id(total.backend)}-requests"}
                  href={backend_href(@filter, total.backend)}
                  kind={:scope}
                  label={"Requests served by #{total.backend}"}
                />
              </div>
            </div>
          </:chart>
          <:table>
            <div class="overflow-x-auto">
              <.live_component
                module={IxwayWeb.DataTable}
                id="cache-economics-table"
                label="Cache economics by backend, model and format"
                rows={Enum.with_index(@rows)}
                row_id={fn {_row, index} -> index end}
                row_height={64}
              >
                <:col
                  :let={{row, _index}}
                  label="Backend / model"
                  field={:backend}
                  sort={fn {row, _index} -> Enum.join([row.backend, row.model], " ") end}
                >
                  <div class="font-medium">{row.backend || "—"}</div>
                  <div class="text-xs text-base-content/60">{row.model || "—"}</div>
                </:col>
                <:col
                  :let={{row, _index}}
                  label="Client format / priced by"
                  field={:dialect}
                  sort={
                    fn {row, _index} ->
                      Enum.join([dialect_label(row.dialect), cost_basis_label(row.cost_basis)], " ")
                    end
                  }
                >
                  <div>{dialect_label(row.dialect)}</div>
                  <div class="text-xs text-base-content/60">
                    {cost_basis_label(row.cost_basis)}
                  </div>
                </:col>
                <:col
                  :let={{row, _index}}
                  label="Requests"
                  field={:requests}
                  sort={fn {row, _index} -> row.requests end}
                  align="right"
                >
                  {delimit(row.requests)}
                </:col>
                <:col
                  :let={{row, _index}}
                  label="Requests reported cache usage"
                  field={:observed}
                  sort={fn {row, _index} -> row.observed end}
                  align="right"
                >
                  {delimit(row.observed)}/{delimit(row.requests)}
                </:col>
                <:col
                  :let={{row, _index}}
                  label={Terms.measure(:cache_read)}
                  field={:read_tokens}
                  sort={fn {row, _index} -> row.read_tokens end}
                  align="right"
                >
                  <.token_count count={row.read_tokens} />
                </:col>
                <:col
                  :let={{row, _index}}
                  label={"#{Terms.measure(:cache_write)}, default lifetime"}
                  field={:write_tokens}
                  sort={fn {row, _index} -> row.write_tokens end}
                  align="right"
                >
                  <.token_count count={row.write_tokens} />
                </:col>
                <:col
                  :let={{row, _index}}
                  label={"#{Terms.measure(:cache_write)}, 5 min"}
                  field={:write_5m_tokens}
                  sort={fn {row, _index} -> row.write_5m_tokens end}
                  align="right"
                >
                  <.token_count count={row.write_5m_tokens} />
                </:col>
                <:col
                  :let={{row, _index}}
                  label={"#{Terms.measure(:cache_write)}, 1 hour"}
                  field={:write_1h_tokens}
                  sort={fn {row, _index} -> row.write_1h_tokens end}
                  align="right"
                >
                  <.token_count count={row.write_1h_tokens} />
                </:col>
                <:col
                  :let={{row, _index}}
                  label="Spend on reads"
                  field={:read_usd}
                  sort={fn {row, _index} -> priced_amount(row, row.read_usd) end}
                  align="right"
                >
                  <.money amount={priced_amount(row, row.read_usd)} unpriced_count={row.unpriced} />
                </:col>
                <:col
                  :let={{row, _index}}
                  label="Spend on writes"
                  field={:write_usd}
                  sort={fn {row, _index} -> priced_amount(row, write_usd(row)) end}
                  align="right"
                >
                  <.money amount={priced_amount(row, write_usd(row))} unpriced_count={row.unpriced} />
                </:col>
                <:col :let={{row, index}} label="Requests" align="right">
                  <.drill
                    id={"cache-row-#{index}-requests"}
                    href={requests_href(@filter, row)}
                    kind={:scope}
                    label="Requests in this cache row"
                  />
                </:col>
              </.live_component>
            </div>
          </:table>
        </.viz>
        <div :if={@rows == []} class="py-8 text-center text-base-content/60">
          No requests in this window.
        </div>
      </.panel>

      <.panel
        :if={@read_at}
        id="subscription-api-equivalent"
        title="Subscription API equivalent"
        subtitle="At API catalog rates"
      >
        <:info label="About the API equivalent">
          Reported tokens at API catalog rates for the serving model; token charges only. An
          illustration, not billed spend, a fee allocation or a saving.
        </:info>
        <div class="p-4 text-sm">
          <span :if={@subscription_priced > 0} id="subscription-estimate-total" class="font-semibold">
            <.money amount={@subscription_estimate} estimated />
            <.basis_marker kind={:estimated} label={Terms.measure(:api_equivalent)} />
          </span>
          <span
            :if={@subscription_priced > 0 and @subscription_priced < @subscription_requests}
            id="subscription-estimate-excluded"
            class="text-base-content/60"
          >
            · {delimit(@subscription_priced)}/{delimit(@subscription_requests)} requests priced;
            <a id="subscription-estimate-excluded-link" href="#subscription-value-table" class="link">
              {delimit(@subscription_requests - @subscription_priced)} excluded
            </a>
            <.info label="Why requests are excluded">
              A workflow and model row is left out of the total when its usage is incomplete or no
              API catalogue rate matches its serving model. The table below names the reason on
              each such row; the excluded requests are never added as zero.
            </.info>
          </span>
          <span :if={@subscription_priced == 0} id="subscription-estimate-total" class="font-semibold">
            No priceable subscription requests
          </span>
        </div>
        <.fact_list id="subscription-coverage" class="px-4 pb-3">
          <:item label="Priced">
            {delimit(@subscription_priced)}/{delimit(@subscription_requests)} requests
          </:item>
          <:item label="Reported cache fields">
            {delimit(@subscription_cache_reported)}/{delimit(@subscription_eligible)}
            <.info label="About missing cache fields">
              A missing cache field is not a measured zero. Compare workflow versions with similar
              coverage and task mix.
            </.info>
          </:item>
        </.fact_list>
        <div
          class="overflow-x-auto"
          tabindex="0"
          role="region"
          aria-label="Subscription value by workflow"
        >
          <%!-- sort: none — grouped by workflow, version and serving model --%>
          <table class="table table-sm" id="subscription-value-table">
            <thead>
              <tr>
                <th>Workflow / version</th>
                <th>Serving backend / model</th>
                <th class="text-right">Requests priced</th>
                <th class="w-44 text-right">Token tiers</th>
                <th class="text-right">{Terms.measure(:api_equivalent)}</th>
                <th class="text-right">Per priced request</th>
                <th scope="col"><span class="sr-only">Related requests</span></th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={{row, index} <- Enum.with_index(@subscription_rows)}
                id={"subscription-value-row-#{index}"}
              >
                <td>
                  <div class="font-medium">
                    {row.workflow || row.application || Terms.missing(:purpose)}
                  </div>
                  <div class="text-xs text-base-content/60">
                    {row.version || "No version"}
                    <span :if={row.workflow && row.application}> · {row.application}</span>
                  </div>
                </td>
                <td>
                  <div>{row.backend || Terms.missing(:backend)}</div>
                  <div class="text-xs text-base-content/60">{row.model || Terms.missing(:model)}</div>
                  <div :if={row.reference_provider} class="text-xs text-base-content/60">
                    API reference: {row.reference_provider}
                  </div>
                </td>
                <td class="text-right">
                  {delimit(row.priced_requests)}/{delimit(row.requests)}
                  <div class="text-xs text-base-content/60">
                    {delimit(row.cache_reported)} cache reported
                  </div>
                </td>
                <td class="w-44">
                  <.tier_bar
                    id={"subscription-tiers-#{index}"}
                    size={:compact}
                    uncached_input={row.input}
                    cache_read={row.read}
                    cache_write={subscription_writes(row)}
                    output={row.output}
                  />
                </td>
                <td class="text-right">
                  <.money amount={row.estimated_usd} estimated />
                  <div :if={row.unpriced_reason} class="text-xs text-warning">
                    {Ixway.Pricing.SubscriptionReference.error_label(row.unpriced_reason)}
                  </div>
                  <details :if={row.estimated_usd && row.line_items != []} class="text-left text-xs">
                    <summary class="cursor-pointer">Token rates and tiers</summary>
                    <div :for={line <- row.line_items}>
                      {line.usage_type}: {delimit(line.tokens)} × {Metric.rate(line.usd_per_million)}
                    </div>
                    <div class="break-all text-base-content/60">{row.reference_source}</div>
                  </details>
                </td>
                <td class="text-right"><.money unit amount={row.average_usd} /></td>
                <td class="text-right">
                  <.drill
                    id={"subscription-value-row-#{index}-requests"}
                    href={subscription_requests_href(@filter, row)}
                    kind={:scope}
                    label="Requests in this workflow and model"
                  />
                </td>
              </tr>
              <tr :if={@subscription_rows == []}>
                <td colspan="7" class="py-8 text-center text-base-content/60">
                  No subscription requests in this window.
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.panel>

      <details id="cache-controls-info" class="rounded-box border border-base-300">
        <summary class="cursor-pointer px-4 py-3 font-medium">Caching controls</summary>
        <.panel
          id="cache-controls"
          title="Cache controls"
          subtitle="Ixway's changes to a request"
        >
          <:info label="About cache controls">
            What ixway changes in a request to help the provider cache it. The provider decides what
            it actually caches.
          </:info>
          <div class="grid gap-4 p-4 md:grid-cols-2">
            <div>
              <h3 class="flex items-center gap-1 font-medium">
                Anthropic cache markers
                <.info label="About Anthropic cache markers">
                  Adds a cache marker to a request, or removes old ones past the provider's limit.
                  Anthropic format only, from a harness with a stable session.
                </.info>
              </h3>
              <.fact_list class="mt-1">
                <:item label="Status">
                  {placement_status(@placement_requested, @placement_active, @placement_evidence)}
                </:item>
                <:item label="Mode">{Terms.humanize(@anthropic_mode)}</:item>
                <:item label="Lifetime">{@anthropic_ttl}</:item>
                <:item label="Marker limit">{@provider_limit}</:item>
              </.fact_list>
              <.link
                id="cache-configure-optimization"
                navigate={IxwayWeb.Configure.tab_path("optimization", "caching") <> "#settings-group-prompt_cache"}
                class="link link-primary mt-2 inline-block text-sm"
              >
                Configure →
              </.link>
            </div>
            <div>
              <h3 class="flex items-center gap-1 font-medium">
                OpenAI and Codex
                <.info label="About OpenAI and Codex cache controls">
                  A harness's own cache key or settings always win. Codex subscription requests are
                  never changed; their cost stays with the subscription. Reads and writes are what
                  the provider reports, not a saving.
                </.info>
              </h3>
              <.fact_list class="mt-1">
                <:item label="Session cache key" hint="older models">
                  {control_status(@openai_key_active, @openai_key_requested)}
                </:item>
                <:item label="Explicit placement" hint="GPT-5.6+, Responses">
                  {control_status(@openai_explicit_active, @openai_explicit_requested)}
                </:item>
              </.fact_list>
            </div>
            <div>
              <h3 class="flex items-center gap-1 font-medium">
                Cache-aware routing
                <.info label="About cache-aware routing">
                  A profile can record the backend it would pick from recent cache use for the same
                  key, session, backend and model, without acting on it. A past hit does not
                  guarantee the next.
                </.info>
              </h3>
              <p class="mt-1 text-sm text-base-content/70">Observe only. Routing is unchanged.</p>
              <.link navigate={~p"/routing"} class="link link-primary mt-2 inline-block text-sm">
                View routing decisions
              </.link>
            </div>
          </div>
        </.panel>
      </details>
    </Layouts.app>
    """
  end

  # One bar per backend: what the provider reported reading and writing,
  # across every model it served. Both are token counts, so the stack sums.
  defp backend_totals(rows) do
    rows
    |> Enum.group_by(&(&1.backend || Terms.missing(:backend)))
    |> Enum.map(fn {backend, group} ->
      %{
        backend: backend,
        read: group |> Enum.map(&count(&1.read_tokens)) |> sum_known(&Kernel.+/2),
        write:
          group
          |> Enum.map(
            &sum_known(
              [count(&1.write_tokens), count(&1.write_5m_tokens), count(&1.write_1h_tokens)],
              fn a, b -> a + b end
            )
          )
          |> sum_known(&Kernel.+/2)
      }
    end)
    |> Enum.sort_by(&{-((&1.read || 0) + (&1.write || 0)), &1.backend})
  end

  # Adds what is known; nil only when nothing was.
  defp sum_known(values, add) do
    case Enum.reject(values, &is_nil/1) do
      [] -> nil
      known -> Enum.reduce(known, add)
    end
  end

  defp count(nil), do: nil
  defp count(%Decimal{} = n), do: Decimal.to_integer(n)
  defp count(n) when is_integer(n), do: n

  defp backend_href(filter, backend) do
    if backend == Terms.missing(:backend),
      do: nil,
      else: Drill.to({:requests, Filter.put(filter, {:backend, :eq, backend})}, %{via: :cache})
  end

  defp read_hint(_hits, requests) when requests in [nil, 0], do: nil
  defp read_hint(hits, requests), do: "#{percent_of(hits, requests)} of requests read it"

  defp row_writes(row),
    do:
      sum_known(
        [count(row.write_tokens), count(row.write_5m_tokens), count(row.write_1h_tokens)],
        &Kernel.+/2
      )

  defp priced_amount(row, amount), do: if(row.requests == row.unpriced, do: nil, else: amount)

  defp placement_status(false, _active, _evidence), do: "Off."
  defp placement_status(true, true, _evidence), do: "On, and shown to help on real traffic."

  defp placement_status(true, false, false),
    do: "Turned on, but held back until real traffic shows it helps."

  defp placement_status(true, false, true), do: "Turned on, but not available on this server."

  defp control_status(true, _requested), do: "on"

  defp control_status(false, true),
    do: "turned on, but held back until real traffic shows it helps"

  defp control_status(false, false), do: "off"

  # The stored tokens, as a FinOps reader names them.
  defp dialect_label(nil), do: "Unknown format"
  defp dialect_label(dialect) when is_atom(dialect), do: dialect_label(Atom.to_string(dialect))
  defp dialect_label("anthropic"), do: "Anthropic Messages"
  defp dialect_label("openai_chat"), do: "OpenAI Chat Completions"
  defp dialect_label("openai_completions"), do: "OpenAI Completions"
  defp dialect_label("openai_embeddings"), do: "OpenAI Embeddings"
  defp dialect_label("gemini"), do: "Gemini API"
  defp dialect_label("responses"), do: "OpenAI Responses"
  defp dialect_label("system_one"), do: "Routing judge"
  defp dialect_label(other), do: Terms.humanize(other)

  defp cost_basis_label(nil), do: "Price table"
  defp cost_basis_label("conditional_tariff"), do: "Route price"
  defp cost_basis_label("tariff_missing"), do: "No route price, so unpriced"
  defp cost_basis_label("subscription_unallocated"), do: "Subscription fee, not split per request"
  defp cost_basis_label(other), do: Terms.humanize(other)

  defp write_usd(row),
    do: sum_known([row.write_usd, row.write_5m_usd, row.write_1h_usd], &Decimal.add/2)

  defp subscription_writes(row),
    do: sum_known([row.write, row.write_5m, row.write_1h], &Kernel.+/2)

  defp subscription_requests_href(filter, row) do
    filter =
      [
        {:backend, row.backend},
        {:model, row.model},
        {:application, row.application},
        {:workflow, row.workflow},
        {:workflow_version, row.version}
      ]
      |> Enum.reject(fn {_field, value} -> is_nil(value) end)
      |> Enum.reduce(filter, fn {field, value}, acc -> Filter.put(acc, {field, :eq, value}) end)

    Drill.to({:requests, filter}, %{via: :cache})
  end

  defp requests_href(filter, row) do
    filter =
      [{:backend, row.backend}, {:model, row.model}, {:dialect, row.dialect}]
      |> Enum.reject(fn {_field, value} -> is_nil(value) end)
      |> Enum.reduce(filter, fn {field, value}, acc -> Filter.put(acc, {field, :eq, value}) end)

    Drill.to({:requests, filter}, %{via: :cache})
  end

  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end
end
