defmodule IxwayWeb.SessionLive.Show.Summary do
  @moduledoc "Session labels, outputs, metering and request tables for full and metadata-only views."

  use IxwayWeb, :html

  import IxwayWeb.RequestComponents, only: [pending?: 1, request_model: 1, request_status: 1]

  alias Ixway.Observe.Extract.WorkContext
  alias Ixway.Query.Filter

  alias IxwayWeb.{Drill, Labeling, RequestComponents, Terms}
  alias IxwayWeb.TimeText

  # The folded summary's subtitle: the purpose's first words, never a paragraph.
  defp purpose_scope(purpose) when is_binary(purpose) do
    case String.split(purpose) do
      words when length(words) > 6 -> words |> Enum.take(6) |> Enum.join(" ") |> Kernel.<>("…")
      words -> Enum.join(words, " ")
    end
  end

  defp purpose_scope(other), do: other

  # The turns tagged with a keyword, where `/turns` admits the reader
  # (`IxwayWeb.Drill`'s `reader`); a custody reader of this page gets none.
  defp keyword_href(keyword, via, reader),
    do:
      Drill.to(
        {:turns, Filter.put(Filter.new(:turns), {:keyword, :eq, keyword})},
        %{window: :all, via: via, reader: reader}
      )

  attr :summary, :map, required: true
  attr :labeling, :atom, required: true
  attr :folded, :boolean, required: true
  attr :via, :atom, default: nil, doc: "the page's origin, which every drill carries (ADR-0216)"
  attr :reader, :map, required: true, doc: "`AccessPolicy.link_admission/1`"

  # The session's own label (ADR-0034). Inferred prose is marked as inferred
  # and kept visually apart from the detector-proven line beneath it — the
  # project's rule is that detectors prove existence and the labeler only
  # names, and a reader must never have to guess which they are reading.
  @doc "Shows inferred labels separately from detected session properties."
  @spec session_summary(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def session_summary(assigns) do
    assigns =
      assigns
      |> assign(
        :purpose,
        assigns.summary.state == :labeled && purpose_scope(assigns.summary.insight.purpose)
      )
      |> assign(:property_count, property_count(assigns.summary))

    ~H"""
    <.panel
      :if={@summary.state == :labeled}
      id="session-summary"
      title="Session Summary"
      subtitle={@folded && @purpose}
      collapsible
      toggle_value="summary"
      collapsed={@folded}
    >
      <:info label="About this summary">
        Inferred from this session's turn labels: a summary, not a measurement.
      </:info>
      <div :if={!@folded} class="space-y-3 px-4 py-3">
        <%!--
          The conversation has taken content since this summary was attached
          to it (ADR-0041), so it describes less than the session now
          contains. Said plainly rather than hidden: the summary is not wrong,
          it is behind, and the next labeling pass replaces it. Detected by
          timestamp, so it errs towards saying "behind" — the cheap mistake.
        --%>
        <p
          :if={@summary.stale?}
          id="session-summary-stale"
          class="flex items-center gap-2 text-xs text-warning"
        >
          <.icon name="hero-arrow-path" class="size-3.5" />
          <span>
            The session has continued since this was written — awaiting a refreshed label.
          </span>
        </p>

        <p class="flex items-start gap-2 text-base font-medium">
          <span class="mt-0.5 shrink-0 text-base-content/40" title="Inferred by a model">✦</span>
          <span>{@summary.insight.purpose}</span>
        </p>

        <p
          :if={@summary.insight.narrative}
          class="flex items-start gap-2 text-sm text-base-content/70"
        >
          <span class="mt-0.5 shrink-0 text-base-content/30">✦</span>
          <span>{@summary.insight.narrative}</span>
        </p>

        <details id="session-properties" class="text-sm">
          <summary class="cursor-pointer text-base-content/70">
            Properties · {@property_count}
          </summary>
          <div class="mt-2 space-y-3">
            <%!--
          One item per project: contexts sharing a repository (or, without
          one, a name) collapse, listing every workspace they were seen in.
        --%>
            <ul
              :if={work_contexts(@summary.insight) != []}
              id="session-work-context"
              class="space-y-1 text-xs"
            >
              <li
                :for={{context, index} <- Enum.with_index(work_contexts(@summary.insight))}
                id={"session-work-context-#{index}"}
              >
                <details :if={context["repository"] || context["workspace"]}>
                  <summary class="cursor-pointer">
                    <span class="badge badge-outline">{context["name"]}</span>
                    <span class="text-base-content/60">{context["source"]}</span>
                  </summary>
                  <p :if={context["repository"]} class="break-all font-mono text-base-content/70">
                    {context["repository"]}
                  </p>
                  <p :if={context["workspace"]} class="break-all font-mono text-base-content/70">
                    {context["workspace"]}
                  </p>
                </details>
                <div :if={!(context["repository"] || context["workspace"])}>
                  <span class="badge badge-outline">{context["name"]}</span>
                  <span class="text-base-content/60">{context["source"]}</span>
                </div>
              </li>
            </ul>

            <%!--
          Each facet names the other sessions like this one — the sessions
          index narrowed to it, over all time, since a session is not a
          window — and a keyword names the turns tagged with it.
        --%>
            <div class="flex flex-wrap items-center gap-1.5">
              <.link
                id="session-facet-activity"
                navigate={like_this(:activity, @summary.insight.primary_activity, @via)}
                class="badge badge-ghost badge-sm link-hover"
                title="Sessions with a turn of this activity"
              >
                <.term value={@summary.insight.primary_activity} />
              </.link>
              <.link
                id="session-facet-domain"
                navigate={like_this(:domain, @summary.insight.primary_domain, @via)}
                class="badge badge-ghost badge-sm link-hover"
                title="Sessions with a turn in this domain"
              >
                <.term value={@summary.insight.primary_domain} />
              </.link>
              <.link
                id="session-facet-archetype"
                navigate={like_this(:archetype, @summary.insight.archetype, @via)}
                class="badge badge-outline badge-sm link-hover"
                title="Sessions of this archetype"
              >
                <.term value={@summary.insight.archetype} />
              </.link>
              <%!--
            Outcome renders with its evidence in the same cell, never as a
            score. `delivered` is gated on detector-proven work products, so
            the count beside it is what let the claim stand.
          --%>
              <.link
                id="session-outcome"
                navigate={like_this(:outcome, @summary.insight.outcome, @via)}
                title="Sessions that ended this way"
                class={[
                  "badge badge-sm link-hover",
                  @summary.insight.outcome == "delivered" && "badge-success badge-soft",
                  @summary.insight.outcome in ~w(blocked inconclusive) && "badge-warning badge-soft",
                  @summary.insight.outcome in ~w(partial answered) && "badge-ghost"
                ]}
              >
                <.term value={@summary.insight.outcome} />
              </.link>
              <span class="text-xs text-base-content/60">
                {delimit(@summary.insight.hard_products)} detector-proven {ngettext(
                  "product",
                  "products",
                  @summary.insight.hard_products
                )}
              </span>
              <span
                :for={keyword <- Enum.take(@summary.insight.keywords, 3)}
                class="badge badge-ghost badge-xs"
              >
                <.link
                  :if={keyword_href(keyword, @via, @reader)}
                  id={"session-keyword-#{keyword}"}
                  navigate={keyword_href(keyword, @via, @reader)}
                  class="link-hover"
                  title="Turns tagged with this keyword"
                >
                  {keyword}
                </.link>
                <span
                  :if={is_nil(keyword_href(keyword, @via, @reader))}
                  id={"session-keyword-#{keyword}"}
                >
                  {keyword}
                </span>
              </span>
              <span
                :if={length(@summary.insight.keywords) > 3}
                id="session-keywords-more"
                class="text-xs text-base-content/60"
              >
                +{length(@summary.insight.keywords) - 3}
              </span>
            </div>

            <%!--
          What the model was shown. A purpose drawn from 50 of 1,418 turns is
          a different claim from one drawn from all six, and the row records
          which so the page can say so.
        --%>
            <p class="text-xs text-base-content/60">
              read {delimit(@summary.insight.turns_seen)} of {delimit(@summary.insight.turns_total)} turns<span :if={
                @summary.insight.truncated
              }>
            (the rest as an exact activity mix)</span>· summarized by {@summary.insight.model_id} · taxonomy {@summary.insight.session_taxonomy_version}
            </p>
          </div>
        </details>
      </div>
    </.panel>

    <%!--
      Four different absences, four different literals. An empty panel would
      collapse "still running", "waiting on a pass", "the tier is off" and
      "nothing here is labeled" into one blank space, which tells a reader
      nothing about which of them to act on.
    --%>
    <Labeling.notice
      :if={@summary.state != :labeled}
      reader={@reader}
      id="session-summary-absent"
      topic={{:session, @summary.state}}
      state={@labeling}
    />
    """
  end

  # How many facts the Properties disclosure holds: the four facets, each
  # work context and each keyword.
  defp property_count(%{state: :labeled, insight: insight}),
    do: 4 + length(work_contexts(insight)) + length(insight.keywords)

  defp property_count(_summary), do: 0

  # Kinds by count, most first. A session can produce a dozen kinds,
  # so the cell shows the top few and counts the rest rather than wrapping
  # into a second strip.
  @outputs_shown 12
  @output_kind_labels %{
    "commit" => {"commit", "commits"},
    "pull_request" => {"PR", "PRs"},
    "merge" => {"merge", "merges"},
    "file" => {"file", "files"},
    "deployment" => {"deploy", "deploys"}
  }

  attr :outputs, :list, required: true
  attr :session_id, :string, required: true
  attr :via, :atom, default: nil, doc: "the page's origin, which every drill carries (ADR-0216)"

  # What the session produced (ADR-0067), as a cell of the timeline's summary
  # strip: distinct outputs counted by kind, then the outputs themselves as
  # chips — each to its turn's row, or out to the thing itself when the
  # repository resolved. Bounded: a session that wrote two hundred files
  # shows twelve and says so.
  @doc "Shows a bounded list of the session’s recorded outputs."
  @spec outputs_strip(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def outputs_strip(assigns) do
    counts =
      assigns.outputs
      |> Enum.group_by(& &1.kind)
      |> Enum.map(fn {kind, rows} -> {kind, length(rows)} end)
      |> Enum.sort_by(fn {kind, count} -> {-count, kind} end)

    {shown, rest} = Enum.split(assigns.outputs, @outputs_shown)

    assigns =
      assigns
      |> assign(:counts, counts)
      |> assign(:shown, shown)
      |> assign(:more, length(rest))

    ~H"""
    <%!-- drill: none — each output inside the tile links to its own page --%>
    <.stat id="session-outputs" label="Outputs" icon="hero-cube">
      <p
        :if={@outputs == []}
        id="session-outputs-empty"
        class="text-xs font-normal tracking-normal text-base-content/60"
        title="Outputs are recorded from tool results while content is kept: commits, pull requests, merges, files, deployments"
      >
        none recorded
      </p>
      <div
        :if={@outputs != []}
        id="session-outputs-counts"
        class="text-sm font-normal tracking-normal"
      >
        <span :for={{{kind, count}, index} <- Enum.with_index(@counts)} id={"session-outputs-#{kind}"}>
          <span :if={index > 0} class="text-base-content/30"> · </span>
          <.metric_number class="font-semibold" value={count} />
          {output_kind_label(kind, count)}
        </span>
      </div>
      <div
        :if={@outputs != []}
        id="session-outputs-list"
        class="mt-1.5 flex flex-wrap gap-1 text-xs font-normal tracking-normal"
      >
        <.output_chip
          :for={output <- @shown}
          via={@via}
          output={output}
          id={"session-output-#{output.id}"}
        />
        <span :if={@more > 0} class="badge badge-ghost badge-xs text-base-content/70">
          +{@more} more
        </span>
      </div>
    </.stat>
    """
  end

  defp output_kind_label(kind, count) do
    {one, many} = Map.get(@output_kind_labels, kind, {kind, kind <> "s"})
    if count == 1, do: one, else: many
  end

  attr :output, :map, required: true
  attr :id, :string, required: true
  attr :via, :atom, default: nil, doc: "the page's origin, which every drill carries (ADR-0216)"

  # One output as a chip: it opens the output's own page (`/outputs/:id`,
  # ADR-0067 slice 2) whether it sits on the strip or on a turn row, and
  # carries a link out beside it only when the project opted in.
  @doc "Links to a recorded output and shows its kind and provenance."
  @spec output_chip(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def output_chip(assigns) do
    assigns =
      assigns
      |> assign(:href, Drill.to({:output, assigns.output.id}, %{via: assigns.via}))
      |> assign(:label, output_label(assigns.output))

    ~H"""
    <span class="inline-flex items-center gap-0.5">
      <.link
        id={@id}
        navigate={@href}
        title={output_title(@output)}
        class="badge badge-ghost badge-xs gap-1 font-mono hover:bg-base-300"
      >
        <span class="font-sans text-base-content/60">{@output.role}</span>
        <span class="max-w-48 truncate">{@label}</span>
      </.link>
      <a
        :if={@output.href}
        id={"#{@id}-external"}
        href={@output.href}
        target="_blank"
        rel="noopener"
        title="Open outside ixway"
        class="text-base-content/50 hover:text-base-content"
      >
        <.icon name="hero-arrow-top-right-on-square" class="size-2.5" />
      </a>
    </span>
    """
  end

  defp output_label(%{locator_kind: "sha", locator: sha}), do: String.slice(sha, 0, 7)

  defp output_label(%{locator_kind: "url", kind: "pull_request", locator: url}),
    do: "PR " <> Path.basename(url)

  defp output_label(%{locator_kind: "url", kind: "merge", locator: url}),
    do: "merge " <> Path.basename(url)

  defp output_label(%{locator_kind: "path", title: title}) when is_binary(title), do: title
  defp output_label(%{locator_kind: "command", kind: kind}), do: kind <> " (command only)"
  defp output_label(%{locator: locator}), do: locator

  defp output_title(output) do
    Enum.join(
      Enum.reject(
        [output.kind, output.locator, output.title, output.repository, output.confidence],
        &is_nil/1
      ),
      " · "
    )
  end

  attr :pending, :list, required: true
  attr :matching, :list, required: true
  attr :via, :any, required: true

  @doc "Shows pending and settled requests under the current session filter."
  @spec session_request_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def session_request_table(assigns) do
    # The ledger already reads newest first. In-flight rows lead that order
    # and stay in the same searchable population as settled requests.
    rows = assigns.pending ++ Enum.map(assigns.matching, &RequestComponents.record_row/1)
    assigns = assign(assigns, :rows, rows)

    ~H"""
    <div :if={@rows == []} id="session-requests-empty">
      <.empty_state reason={:filtered} title="No requests match these filters" clear_event={nil}>
        Matching requests appear here as they finish.
      </.empty_state>
    </div>
    <.live_component
      :if={@rows != []}
      module={IxwayWeb.DataTable}
      id="session-requests-table"
      label="Requests"
      rows={@rows}
      row_id={& &1.id}
      row_drill={&Drill.to({:request, if(pending?(&1), do: nil, else: &1.id)}, %{via: @via})}
      page_size={5}
      row_height={40}
    >
      <:col
        :let={row}
        label={IxwayWeb.Terms.measure(:time)}
        sort={:requested_at}
        width={160}
        grow={false}
      >
        <span
          class="whitespace-nowrap font-mono text-xs"
          title={TimeText.format(row.requested_at, :second)}
        >
          {TimeText.display(row.requested_at, :short)}
        </span>
      </:col>
      <:col :let={row} label="Model" sort={:requested_model} width={176} grow>
        <.request_model request={row} compact />
      </:col>
      <:col :let={row} label="Status" field={:status} sort={&request_status_value/1} width={118}>
        <.request_status request={row} />
      </:col>
      <:col :let={row} label={Terms.measure(:duration)} sort={:duration_ms} align="right" width={136}>
        <.duration ms={row.duration_ms} />
      </:col>
      <:col :let={row} label="Cost" sort={:cost_usd} align="right" width={102}>
        <.money amount={row.cost_usd} unpriced={row.unpriced} pending={pending?(row)} unit />
      </:col>
      <:col :let={row} label="Resolved model" sort={:resolved_model} hidden>
        {row.resolved_model || "—"}
      </:col>
      <:col :let={row} label="Backend" sort={:backend_id} hidden>
        <IxwayWeb.ProviderName.name :if={row.backend_id} backend={row.backend_id} />
        <span :if={is_nil(row.backend_id)}>—</span>
      </:col>
      <:col :let={row} label={Terms.measure(:ttft)} sort={:ttft_ms} align="right" width={88} hidden>
        <.duration ms={row.ttft_ms} />
      </:col>
      <:col :let={row} label="Input → Output" sort={:input_tokens} align="right" width={136} hidden>
        <.token_count count={row.input_tokens} pending={pending?(row)} />
        <span class="text-base-content/30">→</span>
        <.token_count count={row.output_tokens} pending={pending?(row)} />
      </:col>
    </.live_component>
    """
  end

  defp request_status_value(%{pending: true}), do: "in flight"
  defp request_status_value(row), do: row.status

  attr :billing, :map, required: true

  @doc "Shows provider usage meters with their reporting coverage."
  @spec session_billing(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def session_billing(assigns) do
    ~H"""
    <div id="session-billing" class="ix-stats">
      <%!-- drill: none — this session's scoped usage; the Billed tab supplies the breakdown --%>
      <.stat
        id="session-input"
        label="Uncached input"
        icon="hero-arrow-right-end-on-rectangle"
        tone={:hero}
        hint={meter_hint(@billing.fresh_input, @billing.requests, "Excludes cache reads and writes")}
      >
        <.metric_number value={@billing.fresh_input.tokens} />
        <:info label="About uncached input">
          Total input including cache reads and writes: {meter_detail(
            @billing.input,
            @billing.requests
          )}.
        </:info>
      </.stat>
      <.stat
        id="session-output"
        label="Output tokens"
        icon="hero-arrow-left-start-on-rectangle"
        hint={meter_hint(@billing.output, @billing.requests, "Includes reported reasoning")}
      >
        <.metric_number value={@billing.output.tokens} />
      </.stat>
      <.stat id="session-cache" label="Prompt cache" icon="hero-circle-stack">
        <dl class="grid grid-cols-[1fr_auto] gap-x-2 gap-y-1 text-sm font-normal tracking-normal">
          <dt class="text-base-content/70">Cache read</dt>
          <dd id="session-cache-read" class="text-right font-semibold">
            <.token_count count={@billing.cache_read.tokens} compact />
          </dd>
          <dt class="text-base-content/70">Cache write</dt>
          <dd id="session-cache-write" class="text-right font-semibold">
            <.token_count count={@billing.cache_write.tokens} compact />
          </dd>
        </dl>
        <:note>
          <span id="session-cache-share" class="text-base-content/70">
            {cache_share_hint(@billing.cache_read_share, @billing.requests)}
          </span>
        </:note>
        <:info label="About prompt cache usage">
          The cache-read percentage is the share of total input read from cache, using requests
          that reported both counts ({@billing.cache_read_share.reported}/{@billing.requests}).
          Cache read: {meter_detail(@billing.cache_read, @billing.requests)}.
          Cache write: {meter_detail(@billing.cache_write, @billing.requests)}.
        </:info>
      </.stat>
    </div>
    """
  end

  @doc "Explains reporting coverage for a usage meter."
  @spec meter_hint(meter :: map(), requests :: non_neg_integer(), label :: String.t()) ::
          String.t()
  def meter_hint(%{reported: reported}, requests, label)
      when reported == requests and requests > 0,
      do: label

  def meter_hint(%{reported: 0}, _requests, _label), do: "Not reported"

  def meter_hint(%{reported: reported}, requests, _label),
    do: "Known subtotal · #{reported}/#{requests} requests reported"

  defp cache_share_hint(%{read: read, input: input, reported: reported}, requests)
       when input > 0 do
    share = "#{percent_of(read, input)} cache read"
    if reported < requests, do: "#{share} · #{reported}/#{requests} requests", else: share
  end

  defp cache_share_hint(_share, _requests), do: "Cache-read share unavailable"

  defp meter_detail(%{tokens: nil}, _requests), do: "—"

  defp meter_detail(meter, requests),
    do: "#{delimit(meter.tokens)} tokens (#{meter.reported}/#{requests} requests reported)"

  defp work_contexts(insight), do: WorkContext.projects(insight.work_context)

  # "Other sessions like this": the index narrowed to one facet of this
  # session's summary, over all time.

  defp like_this(field, value, via) do
    Drill.to(
      {:sessions, Filter.put(Filter.new(:sessions), {field, :eq, value})},
      %{window: :all, via: via}
    )
  end

  # The page's DataTables, each a function component over only what its
  # cells read. A slot closes over its caller's assigns, and this page's are
  # large; a component keeps the table's copy of them small.
  attr :rows, :list, required: true
  attr :via, :any, required: true

  @doc "Shows the permitted request metadata without opening captured content."
  @spec metadata_requests(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def metadata_requests(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="session-metadata-requests"
      page_size={5}
      row_height={40}
      rows={@rows}
      row_id={& &1.id}
      row_drill={&Drill.to({:request, &1.id}, %{via: @via})}
      sort={{:requested_at, :asc}}
    >
      <:col :let={row} label={IxwayWeb.Terms.measure(:time)} sort={:requested_at}>
        {TimeText.display(row.requested_at, :second)}
      </:col>
      <:col :let={row} label="Model" sort={:model} class="font-mono">
        {row.model || "—"}
      </:col>
      <:col :let={row} label="Status" sort={:status}>
        <.status_badge status={row.status} http_status={row.http_status} />
      </:col>
      <:col :let={row} label="Cost" sort={:cost_usd} align="right" class="is-num">
        <.money amount={row.cost_usd} unpriced={row.unpriced} unit />
      </:col>
    </.live_component>
    """
  end
end
