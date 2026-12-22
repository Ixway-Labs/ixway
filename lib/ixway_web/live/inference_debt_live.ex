defmodule IxwayWeb.InferenceDebtLive do
  @moduledoc """
  Recurring work: is work repeating? One page, two methods behind a switch
  whose choice is the URL's `method=`, so Back, a reload and a saved view
  return to the same one. The two methods keep their own readers, bases and
  filter vocabularies; the page shares only the heading, scope line, filter
  bar, presets and default window.

    * **Candidates** (the default, no `method=`) — `Ixway.Intel.InferenceDebt`:
      requests people repeat, classified by what their runs did — a script, a
      workflow with a model step, duplicate work, model work or a follow-up —
      with the spend of the requests that served them, and the prompts coding
      tools wrote themselves. Read over the `:requests` vocabulary: the
      period, key, model, backend, policy source, work repository, and the
      person or org unit the requests attribute to (ADR-0065), applied to the
      recommendations' member turns by the request that introduced each.
    * **Repeats** (`method=repeats`, formerly Efficiency › Repetition,
      ADR-0212) — counts and tokens, never a price. Repeated tasks: turns
      that opened with byte-identical user text, after a quality floor and a
      harness-markup skip (`Ixway.Observe.Extract.Insights.recurrence_report/1`).
      Commonality clusters: an embedding cluster of turn digests when
      embedding clustering has run, otherwise a word-set (Jaccard) fold of turn
      summaries; exploratory, and Candidates does not use them. Work done
      twice: byte-identical tool calls, loops apart from fan-out
      (`Ixway.Observe.Repetition`). Read over the `:sessions` vocabulary the
      Purpose page uses; the tool-call report narrows through the same filter
      retargeted onto requests, and says what it could not carry.

  Both methods default to a month and offer the Money presets: Candidates
  annualizes what recurred, and a week is a noisy base.
  The retired `/efficiency/repetition` redirects here with `method=repeats`
  and, when it named no window, its old week (`IxwayWeb.RedirectController.repetition/2`); its nav id stays an
  off-nav page for drills and `via=` origins that still name it.

  The full-plane reads run after the LiveView connects, one async task for
  the method shown. No labeling, fingerprinting, training, or sidecar call
  occurs while rendering. The learned-latency gate belongs to Gateway ›
  Providers and the sidecar holdout to `/savings`.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.FilterComponents

  alias Ixway.Intel.InferenceDebt
  alias Ixway.Observe.Extract.Insights
  alias Ixway.Observe.Repetition
  alias Ixway.Query.Filter

  alias IxwayWeb.{
    Charts,
    DataTable,
    Drill,
    ExploreLink,
    Filters,
    Metric,
    ScopeLine,
    Terms,
    TimeText
  }

  @typedoc "How the page answers: candidates for software, or exact repeats."
  @type method :: :candidates | :repeats

  # Each method's allowlist, and how its URL is read. See `IxwayWeb.Filters`.
  @candidate_dims [
    :window,
    :key,
    :model,
    :backend,
    :policy_source,
    :org_unit,
    :principal,
    :work_repository
  ]
  @repeat_dims [
    :window,
    :activity,
    :domain,
    :archetype,
    :outcome,
    :keyword,
    :tool,
    :kind,
    :key,
    :model,
    :org_unit,
    :principal
  ]
  # One default window for both methods, so a switch keeps what the reader
  # sees and a saved view's window means the same on either. Repetition's
  # old week survives its redirect (`RedirectController.repetition/2`).
  @candidate_opts [entity: :requests, default_window: :month, page_params: ["method"]]
  @repeat_opts [entity: :sessions, default_window: :month, page_params: ["method"]]

  @shown_tasks 20
  @sorts ~w(repeats people tokens)a

  # A Jaccard cluster has no stored index, so its address is its members;
  # past this many the URL outgrows a request line, and the row is inert
  # with its reason in the title rather than a link that 431s.
  @addressable_members 64

  # The kinds that point at building something; model work and follow-ups
  # are recurring but not replaceable by software.
  @candidate_kinds [:script, :hybrid, :duplicate]

  @doc """
  The page's default (Candidates) allowlist and codec options, for the tab
  strip, saved views and Ask's page context (`IxwayWeb.AskContext`), which
  read this page's URL the way the page does. `method=` is a page param.
  """
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: filter_spec(:candidates)

  @doc "One method's allowlist and codec options."
  @spec filter_spec(method :: method()) :: {Filters.dims(), Filters.opts()}
  def filter_spec(:candidates), do: {@candidate_dims, @candidate_opts}
  def filter_spec(:repeats), do: {@repeat_dims, @repeat_opts}

  @doc "The allowlist a URL reads under: the method its params name (saved views, Ask)."
  @spec filter_spec_for(params :: map()) :: {Filters.dims(), Filters.opts()}
  def filter_spec_for(params), do: params |> method() |> filter_spec()

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Recurring work")
     |> assign(:reader, IxwayWeb.AccessPolicy.link_admission(socket.assigns.current_scope))
     # Recurring work sits under Money: its spend is read over the periods
     # the other Money pages offer, calendar months included.
     |> assign(:presets, Filters.money_presets())
     |> assign(:loading?, true)
     |> assign(:failed, nil)
     |> assign(:read_at, nil)
     |> assign(:report, empty_report())
     |> assign(:candidate_figures, candidate_figures([]))
     |> assign(:recurrence, nil)
     |> assign(:repeat_totals, nil)
     |> assign(:sort, :repeats)
     |> assign(:clusters, nil)
     |> assign(:twice, nil)
     |> assign(:twice_admitted, MapSet.new())
     |> assign(:dropped, [])}
  end

  # The full-plane reads run after the LiveView connects, with the filter
  # the URL carries; the dead render shows the empty shape.
  @impl true
  def handle_params(params, _uri, socket) do
    method = method(params)
    {_dims, opts} = filter_spec(method)

    socket =
      socket
      |> assign_dims(method)
      |> assign(:method, method)
      |> then(&assign(&1, :filter, Filters.parse(params, &1.assigns.dims, opts)))
      |> assign(:filter_opts, opts)
      |> assign(:via, Filters.via(params))
      |> then(&assign(&1, :method_links, method_links(&1.assigns.filter, method)))

    {:noreply, if(connected?(socket), do: read(socket), else: socket)}
  end

  defp method(%{"method" => "repeats"}), do: :repeats
  defp method(_candidates), do: :candidates

  # Candidates narrows its dimensions to the reader's disclosure; Repeats
  # keeps the allowlist it always had. A method switch rebuilds the options.
  defp assign_dims(%{assigns: %{method: :candidates}} = socket, :candidates),
    do: Filters.assign_reader_dims(socket, @candidate_dims, :requests)

  defp assign_dims(socket, :candidates) do
    socket
    |> assign(:people?, nil)
    |> Filters.assign_reader_dims(@candidate_dims, :requests)
    |> assign(:primary, [:model, :backend, :policy_source, :principal, :org_unit])
  end

  defp assign_dims(%{assigns: %{method: :repeats}} = socket, :repeats), do: socket

  defp assign_dims(socket, :repeats) do
    socket
    |> assign(:people?, nil)
    |> assign(:dims, @repeat_dims)
    |> assign(:options, Filters.options_for(@repeat_dims, :sessions))
    |> assign(:primary, [:tool, :activity, :model, :principal, :org_unit])
  end

  # The switch keeps the slice: the window, and every clause the other
  # method reads as the same field (`Filters.carry/3`, as a tab does).
  defp method_links(filter, current) do
    {_dims, from} = filter_spec(current)

    for {method, label} <- [candidates: "Candidates", repeats: "Repeats"] do
      {_dims, opts} = spec = filter_spec(method)

      {method, label,
       debt_path(method, filter |> Filters.carry(spec, from) |> Filters.encode(opts))}
    end
  end

  defp debt_path(:candidates, query), do: ~p"/inference-debt?#{query}"
  defp debt_path(:repeats, query), do: ~p"/inference-debt?#{Map.put(query, "method", "repeats")}"

  defp authorized_handle_event("filter", params, socket) do
    %{method: method, dims: dims, filter_opts: opts} = socket.assigns
    {:noreply, push_patch(socket, to: debt_path(method, Filters.to_params(params, dims, opts)))}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: debt_path(socket.assigns.method, %{}))}

  defp authorized_handle_event("refresh", _params, socket), do: {:noreply, read(socket)}

  defp authorized_handle_event("sort", %{"sort" => sort}, socket) do
    case Enum.find(@sorts, &(Atom.to_string(&1) == sort)) do
      nil -> {:noreply, socket}
      sort -> {:noreply, assign(socket, :sort, sort)}
    end
  end

  @impl true
  def handle_async(:read, {:ok, result}, socket) do
    {:noreply, socket |> assign(:loading?, false) |> assign(result)}
  end

  def handle_async(:read, {:exit, {:shutdown, :cancel}}, socket), do: {:noreply, socket}

  # The reason is in the server log already, as the task's crash report;
  # the page says what the reader can do instead of printing the term.
  def handle_async(:read, {:exit, _reason}, socket) do
    {:noreply, socket |> assign(:loading?, false) |> assign(:failed, true)}
  end

  # One read for the method shown; a switch mid-read replaces it.
  defp read(socket) do
    %{method: method, filter: filter, current_scope: caller} = socket.assigns

    socket
    |> assign(:loading?, true)
    |> assign(:failed, nil)
    |> start_async(:read, fn -> read_plane(method, filter, caller) end)
  end

  defp read_plane(:candidates, filter, _caller) do
    now = DateTime.utc_now()
    {from, to} = Filter.time_bounds(filter, now)
    report = InferenceDebt.report(from: from, to: to || now, filter: filter)

    %{
      report: report,
      candidate_figures: report.recommendations |> candidates() |> candidate_figures(),
      read_at: DateTime.utc_now()
    }
  end

  # Three independent reads, landed together: a second concurrent async
  # task would contend with the page's own authority checks for the pool.
  defp read_plane(:repeats, filter, caller) do
    {requests, dropped} = ExploreLink.retarget(filter, :requests)

    [
      recurrence: fn -> Insights.recurrence_report(filter: filter, limit: :all) end,
      twice: fn -> Repetition.report(requests) end,
      clusters: fn -> Insights.clusters(filter: filter) end
    ]
    |> Task.async_stream(fn {key, read} -> {key, read.()} end, timeout: :infinity)
    |> Map.new(fn {:ok, entry} -> entry end)
    |> Map.put(:dropped, dropped)
    |> then(&Map.put(&1, :twice_admitted, twice_admitted(caller, &1.twice)))
    |> then(&Map.put(&1, :repeat_totals, repeat_totals(&1.recurrence)))
    |> Map.put(:read_at, DateTime.utc_now())
  end

  defp empty_report do
    %{turns_examined: 0, recommendations: [], harness: [], from: nil, to: nil, min_occurrences: 3}
  end

  ## Candidates

  defp candidates(recommendations),
    do: Enum.filter(recommendations, &(&1.kind in @candidate_kinds))

  defp candidate_figures(candidates) do
    %{
      count: length(candidates),
      spend: priced_period(candidates),
      unpriced: unpriced_rows(candidates),
      parts: spend_parts(candidates)
    }
  end

  defp of_kind(recommendations, kind), do: Enum.filter(recommendations, &(&1.kind == kind))

  # A partial total when any row is unpriced — the tile says so.
  defp priced_period(rows) do
    values = for %{spend: %{period_usd: %Decimal{} = amount}} <- rows, do: amount

    case values do
      [] -> nil
      _ -> Enum.reduce(values, Decimal.new(0), &Decimal.add/2)
    end
  end

  defp unpriced_rows(rows), do: Enum.count(rows, &is_nil(&1.spend.period_usd))

  # The parts of the spend the pricing policy supplied (ADR-0300), worded as
  # Spend words them: an estimate is never billed, and $0.00 by policy is a
  # recorded choice. Over priced rows only, as `priced_period/1` sums them.
  defp spend_parts(rows) when is_list(rows) do
    priced = Enum.filter(rows, &match?(%{spend: %{period_usd: %Decimal{}}}, &1))

    estimated =
      for %{spend: %{estimated_period_usd: %Decimal{} = amount}} <- priced, do: amount

    parts_text(
      if(estimated == [], do: nil, else: Enum.reduce(estimated, &Decimal.add/2)),
      priced |> Enum.map(&Map.get(&1.spend, :policy_zero_requests, 0)) |> Enum.sum()
    )
  end

  defp spend_parts(%{period_usd: nil}), do: nil

  defp spend_parts(spend),
    do:
      parts_text(Map.get(spend, :estimated_period_usd), Map.get(spend, :policy_zero_requests, 0))

  defp parts_text(estimated, policy_zero) do
    [
      estimated && "incl. #{Metric.money(estimated)} estimated, not billed",
      policy_zero > 0 && "#{delimit(policy_zero)} at $0.00 by pricing policy"
    ]
    |> Enum.filter(&is_binary/1)
    |> case do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end

  defp kind_rank(%{kind: kind}), do: Enum.find_index(InferenceDebt.kinds(), &(&1 == kind))

  defp kind_label(:script), do: "Script"
  defp kind_label(:hybrid), do: "Workflow + model step"
  defp kind_label(:duplicate), do: "Duplicate work"
  defp kind_label(:model_work), do: "Model work"
  defp kind_label(:follow_up), do: "Follow-up"

  defp suggestion(:script),
    do:
      "Every run took the same tool steps on different inputs, and none of them wrote content. " <>
        "A script or command could do this without a model."

  defp suggestion(:hybrid),
    do:
      "Every run took the same tool steps, but a step writes content or the result is prose. " <>
        "The data steps can be scripted; the writing still needs a model call."

  defp suggestion(:duplicate),
    do:
      "Runs repeated the same steps on the same inputs. Cache or reuse the result instead of " <>
        "asking again."

  defp suggestion(:model_work),
    do:
      "Runs took different routes each time: recurring judgment, not a procedure. A shared prompt " <>
        "or a cheaper model may help; software will not."

  defp suggestion(:follow_up),
    do: "A conversational step that means whatever the session before it meant."

  defp procedure_line(%{signals: %{procedure: []}}), do: "No tool calls"

  defp procedure_line(%{signals: %{procedure: steps}}) do
    shown = Enum.take(steps, 8)
    more = length(steps) - length(shown)
    Enum.join(shown, " › ") <> if(more > 0, do: " › +#{more}", else: "")
  end

  defp humanize(kind), do: kind |> to_string() |> String.replace("_", " ")

  defp withheld_reason(:insufficient_quality_evidence), do: "quality evidence below threshold"
  defp withheld_reason(:unpriced_comparison), do: "one side is unpriced"

  defp withheld_reason(:policy_priced_comparison),
    do: "the current cost is the pricing policy's, not a declared price"

  defp withheld_reason(:no_positive_saving), do: "no positive saving"
  defp withheld_reason(:no_matching_requests), do: "no matching requests"

  # The task's turns, under the window this report was read over: every
  # wording it was asked in, as recurrence digests (the most common ones,
  # when there are more than a URL carries). A reader `/turns` refuses gets
  # no link (`IxwayWeb.Drill`'s `reader`).
  defp debt_turns_href(%{drill_digests: digests}, filter, reader) do
    Drill.to(
      {:turns, Filter.put(Filter.new(:turns), {:recurrence, :in, digests})},
      %{window: filter.time_range, via: :debt, reader: reader}
    )
  end

  ## Repeats

  defp ctx(filter, reader), do: %{window: filter.time_range, via: :debt, reader: reader}

  # The calls behind "work done twice" open their session and request only
  # where those pages admit the reader (`AccessPolicy.admitted_details/2`).
  defp twice_admitted(caller, %{examples: examples}) do
    refs =
      for {_kind, calls} <- examples,
          call <- calls,
          ref <- [{:session, call.session_id}, {:request, call.request_id}],
          elem(ref, 1),
          do: ref

    IxwayWeb.AccessPolicy.admitted_details(caller, refs)
  end

  defp twice_admitted(_caller, _no_report), do: MapSet.new()

  defp twice_ctx(reader, admitted), do: %{via: :debt, reader: reader, admitted: admitted}

  # Every repeated group, not only the rows shown: repeat runs (turns after
  # the first) and the billed tokens of the repeated turns.
  defp repeat_totals(%{groups: groups}) do
    %{
      repeats: groups |> Enum.map(& &1.repeats) |> Enum.sum(),
      tokens: groups |> Enum.map(& &1.tokens) |> Enum.sum()
    }
  end

  # A set of turns, listed on `/turns` under this page's scope with the row's
  # own leaves replacing the page's clause on the same field. A reader `/turns`
  # refuses gets no link (`IxwayWeb.Drill`'s `reader`).
  defp turns_href(leaves, filter, reader) do
    base = %{filter | entity: :turns} |> Filter.drop(:archetype) |> Filter.drop(:outcome)

    narrowed =
      Enum.reduce(leaves, base, fn {field, _op, _value} = leaf, acc ->
        acc |> Filter.drop(field) |> Filter.put(leaf)
      end)

    Drill.to({:turns, narrowed}, ctx(filter, reader))
  end

  # An embedding cluster is addressed by its index in the current
  # generation; a Jaccard one by its members, while they fit a URL.
  defp cluster_href(%{cluster_index: index}, filter, reader) when is_integer(index),
    do: turns_href([{:cluster, :eq, index}], filter, reader)

  defp cluster_href(%{turn_ids: turn_ids}, filter, reader)
       when length(turn_ids) <= @addressable_members,
       do: turns_href([{:id, :in, turn_ids}], filter, reader)

  defp cluster_href(_too_many_members, _filter, _reader), do: nil

  defp recurrence_href(%{text_sha256: sha}, filter, reader),
    do: turns_href([{:recurrence, :eq, Base.encode16(sha, case: :lower)}], filter, reader)

  defp humanize_kind(kind), do: String.replace(kind, "_", " ")

  defp recurrence_key(%{text_sha256: sha}),
    do: Base.encode16(binary_part(sha, 0, 6), case: :lower)

  defp recurrence_label(%{sample: sample}) when is_binary(sample), do: sample

  defp recurrence_label(%{text_sha256: sha}),
    do: Base.encode16(binary_part(sha, 0, 8), case: :lower) <> " (content not retained)"

  # What a cluster is, said on the row: an index means embedding
  # clustering ran; otherwise the word-set fold answered.
  defp cluster_method(%{cluster_index: index}) when is_integer(index), do: "embedding cluster"
  defp cluster_method(_jaccard), do: "word-overlap cluster (approximate)"

  # Rows of one read share a method; the word-overlap fold is greedy and
  # order-dependent, so it is named approximate beside the chart rather
  # than hidden — on deployments without an embedder it is the only signal.
  defp approximate?(clusters), do: Enum.any?(clusters, &(not Map.has_key?(&1, :cluster_index)))

  defp clusters_indexed(clusters), do: Enum.with_index(clusters)

  # The top tasks by the chosen measure; the rest stay behind "top N of M".
  defp shown_tasks(%{groups: groups}, sort),
    do: groups |> Insights.order_recurrence(sort) |> Enum.take(@shown_tasks)

  # Bars: how many repeat runs each task accounts for (turns after the
  # first). Counts, never a price: what a recurring task costs is the
  # Candidates method's.
  defp recurrence_bars(rows, filter, reader) do
    for row <- rows,
        do: %{
          label: recurrence_label(row),
          value: row.repeats,
          drill: recurrence_href(row, filter, reader)
        }
  end

  defp reach_label(%{reach: :shared}), do: "shared"
  defp reach_label(%{reach: :personal}), do: "personal"
  defp reach_label(%{reach: :unknown}), do: "unattributed"

  # People is a count of resolved principals only; none resolved is unknown.
  defp people_count(%{reach: :unknown}), do: nil
  defp people_count(%{people: people}), do: people

  defp seen(nil), do: "—"
  defp seen(at), do: TimeText.display(at, :short)

  defp excluded_total(%{excluded: excluded}), do: excluded |> Map.values() |> Enum.sum()

  defp sorts, do: @sorts
  defp sort_label(:repeats), do: "Repeats"
  defp sort_label(:people), do: "People"
  defp sort_label(:tokens), do: Terms.measure(:billed_tokens)

  defp cluster_bars(rows, filter, reader) do
    for row <- rows,
        do: %{label: row.summary, value: row.turns, drill: cluster_href(row, filter, reader)}
  end

  defp twice_kind("loops"), do: :loops
  defp twice_kind("fan_out"), do: :fan_out

  defp twice_rows(twice),
    do: [{"loops", "Loops", twice.loops}, {"fan_out", "Fan-out", twice.fan_out}]

  defp twice_bars(twice) do
    for {_key, label, finding} <- twice_rows(twice),
        do: %{label: label, value: finding.tokens, drill: nil}
  end

  ## Heading

  # Candidates says how many turns it examined; Repeats how many tasks
  # repeated. A loading Candidates read shows the window alone.
  defp scope_line(:candidates, filter, _population, _read_at, true),
    do: ScopeLine.read(filter, nil, nil)

  defp scope_line(:candidates, filter, %{turns_examined: turns}, read_at, false),
    do: ScopeLine.read(filter, "#{delimit(turns)} turns examined", read_at)

  defp scope_line(:repeats, filter, %{total: total}, read_at, _loading?),
    do: ScopeLine.read(filter, {total, "repeated task"}, read_at)

  defp scope_line(:repeats, filter, nil, _read_at, _loading?),
    do: ScopeLine.read(filter, nil, nil)

  defp method_label(:candidates), do: "Candidates"
  defp method_label(:repeats), do: "Repeats"

  ## Components

  @doc false
  # A model-work recommendation's downgrade hypotheses and the ones withheld.
  # Public for its component test only.
  attr :recommendation, :map, required: true

  def downgrade_lines(assigns) do
    ~H"""
    <%!--
      Neutral, not green: a downgrade is a configured hypothesis priced
      against the candidate model's list price, not a measured saving.
    --%>
    <p
      :for={downgrade <- @recommendation.downgrades}
      id={"debt-downgrade-#{@recommendation.id}-#{downgrade.to_model}"}
    >
      Downgrade to {downgrade.to_model} might save
      <.money amount={downgrade.annual_saving_usd} estimated />
      <.basis_marker kind={:estimated} />
      a year; delivered in {downgrade.evidence.delivered_sessions} of {downgrade.evidence.labeled_sessions} labeled sessions; {downgrade.requests} requests priced at the candidate's rate.
    </p>
    <p :for={withheld <- @recommendation.withheld_downgrades} class="text-base-content/60">
      Downgrade to {withheld.to_model} withheld: {withheld_reason(withheld.reason)}.
    </p>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true

  defp panel_skeleton(assigns) do
    ~H"""
    <.panel title={@title}>
      <div id={@id} class="space-y-2 px-4 py-3" role="status">
        <span class="sr-only">Loading {String.downcase(@title)}…</span>
        <span class="ix-skel is-label"></span>
        <span class="ix-skel"></span>
        <span class="ix-skel"></span>
      </div>
    </.panel>
    """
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
      active={:debt}
      filter={@filter}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title="Recurring work"
          scope={
            scope_line(
              @method,
              @filter,
              if(@method == :repeats, do: @recurrence, else: @report),
              @read_at,
              @loading?
            )
          }
          ask={
            %{
              page: "Recurring work",
              method: method_label(@method),
              window: Filters.window_short(@filter)
            }
          }
          current_scope={@current_scope}
          views={@saved_views}
        >
          <:info label="About recurring work">
            Candidates: requests repeated across sessions, classified by what their runs did, with
            what they cost, not a saving. Repeats: identical tasks, similar turns and tool calls made
            twice, in counts and tokens, never a price.
          </:info>
        </.page_heading>

        <div class="flex items-center gap-2">
          <div id="debt-method-switch" class="ix-window" role="group" aria-label="Method">
            <.link
              :for={{method, label, href} <- @method_links}
              id={"debt-method-#{method}"}
              patch={href}
              aria-current={method == @method && "page"}
            >
              {label}
            </.link>
          </div>
          <button
            id="debt-refresh"
            aria-label="Refresh recurring work"
            phx-click="refresh"
            disabled={@loading?}
            class="btn btn-sm btn-ghost"
          >
            <.icon name="hero-arrow-path" class={["size-4", @loading? && "animate-spin"]} />
          </button>
        </div>
      </div>
      <Layouts.page_tabs active={:debt} filter={@filter} />

      <.filter_bar
        primary={@primary}
        id="debt-filters"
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
        clear={debt_path(@method, %{})}
        options={@options}
      />

      <div
        :if={@failed}
        id="debt-read-failed"
        role="alert"
        class="alert alert-error alert-soft text-sm"
      >
        <.icon name="hero-exclamation-circle" class="size-4 shrink-0" />
        <span>Reading failed. Refresh to retry; the server log has the reason.</span>
      </div>

      <.candidates_view
        :if={@method == :candidates}
        report={@report}
        figures={@candidate_figures}
        loading?={@loading?}
        filter={@filter}
        reader={@reader}
      />

      <.repeats_view
        :if={@method == :repeats}
        recurrence={@recurrence}
        totals={@repeat_totals}
        sort={@sort}
        clusters={@clusters}
        twice={@twice}
        twice_admitted={@twice_admitted}
        dropped={@dropped}
        filter={@filter}
        reader={@reader}
      />
    </Layouts.app>
    """
  end

  attr :report, :map, required: true
  attr :figures, :map, required: true
  attr :loading?, :boolean, required: true
  attr :filter, Filter, required: true
  attr :reader, :any, required: true

  defp candidates_view(assigns) do
    ~H"""
    <div class="ix-stats">
      <%!-- drill: none — a total over the table beneath, which is the detail --%>
      <.stat id="debt-candidate-spend" label="Spend in candidates" icon="hero-banknotes" tone={:hero}>
        <:info label="About spend in candidates">
          What the candidates' requests cost in this window, not what replacing them would save:
          the cost of building and running a replacement is unknown.
        </:info>
        <.money compact amount={@figures.spend} unpriced_count={@figures.unpriced} />
        <:note :if={@figures.parts}>
          <span id="debt-candidate-spend-parts" class="text-xs text-base-content/60">
            {@figures.parts}
          </span>
        </:note>
      </.stat>
      <%!-- drill: none — a count of the table's candidate rows --%>
      <.stat
        id="debt-recommendations"
        label="Software candidates"
        icon="hero-arrow-path-rounded-square"
      >
        <:info label="About software candidates">
          Recurring tasks classified as a script, a workflow with a model step, or duplicate work.
          Model work and follow-ups are listed in the table but are not candidates.
        </:info>
        <.metric_number value={@figures.count} />
      </.stat>
    </div>

    <.panel
      id="debt-all"
      title="Recurring tasks"
      subtitle={"Seen #{@report.min_occurrences}+ times across sessions"}
    >
      <div :if={@loading? and @report.recommendations == []} id="debt-loading" role="status">
        <span class="sr-only">Loading…</span>
        <span class="ix-skel is-label"></span>
        <span class="ix-skel mt-2"></span>
        <span class="ix-skel mt-2"></span>
      </div>
      <div
        :if={!@loading? and @report.recommendations == []}
        id="debt-empty"
        class="py-10 text-center text-sm text-base-content/60"
      >
        <.icon name="hero-cube-transparent" class="mx-auto mb-3 size-8 opacity-40" />
        No recurring task in this window ran the same procedure often enough to suggest a
        replacement.
      </div>
      <.live_component
        :if={@report.recommendations != []}
        module={DataTable}
        id="debt-table"
        rows={@report.recommendations}
        row_id={& &1.id}
        row_drill={&debt_turns_href(&1, @filter, @reader)}
        sort={{:spend, :desc}}
      >
        <:col :let={r} label="Request" sort={&String.downcase(&1.sample || "")} field={:request}>
          <span class="block max-w-md truncate">{r.sample}</span>
          <span class="block max-w-md truncate font-mono text-xs text-base-content/60">
            {procedure_line(r)}
          </span>
        </:col>
        <:col :let={r} label="Kind" sort={&kind_rank/1} field={:kind}>
          <span class="badge badge-ghost badge-sm whitespace-nowrap">{kind_label(r.kind)}</span>
        </:col>
        <:col :let={r} label="Runs" sort={:occurrences} align="right">
          {delimit(r.occurrences)}
        </:col>
        <:col :let={r} label="Sessions" sort={:sessions} align="right">
          {delimit(r.sessions)}
        </:col>
        <:col
          :let={r}
          label="Same steps"
          sort={& &1.signals.procedure_agreement}
          field={:agreement}
          align="right"
        >
          {percent(r.signals.procedure_agreement)}
        </:col>
        <:col
          :let={r}
          label={Terms.measure(:spend)}
          sort={& &1.spend.period_usd}
          field={:spend}
          align="right"
          class="is-num"
        >
          <.money amount={r.spend.period_usd} unpriced={is_nil(r.spend.period_usd)} />
          <span :if={spend_parts(r.spend)} class="block text-xs text-base-content/60">
            {spend_parts(r.spend)}
          </span>
        </:col>
      </.live_component>

      <div
        :for={r <- of_kind(@report.recommendations, :model_work)}
        :if={r.downgrades != [] or r.withheld_downgrades != []}
        id={"debt-downgrades-#{r.id}"}
        class="space-y-1 border-t border-base-300 px-4 py-3 text-xs"
      >
        <p class="font-medium">{r.sample}</p>
        <.downgrade_lines recommendation={r} />
      </div>

      <.disclosure
        :if={@report.recommendations != []}
        id="debt-kinds"
        summary="What each kind suggests"
        class="mx-4 mb-3"
      >
        <.fact_list>
          <:item :for={kind <- InferenceDebt.kinds()} label={kind_label(kind)}>
            {suggestion(kind)}
          </:item>
        </.fact_list>
      </.disclosure>
    </.panel>

    <.panel id="debt-harness" title="Harness automation" subtitle="Prompts a coding tool wrote">
      <:info label="About harness automation">
        Status lines, compactions, recaps, title generation, approval reviewers and other requests
        a coding tool sends on its own. They recur by design; the lever is the tool's
        configuration, not software.
      </:info>
      <div
        :if={!@loading? and @report.harness == []}
        id="debt-harness-empty"
        class="px-4 py-6 text-sm text-base-content/60"
      >
        No harness-written requests in this window.
      </div>
      <.live_component
        :if={@report.harness != []}
        module={DataTable}
        id="debt-harness-table"
        rows={@report.harness}
        row_id={& &1.kind}
        sort={{:occurrences, :desc}}
      >
        <:col :let={h} label="Harness request" sort={:kind}>{humanize(h.kind)}</:col>
        <:col :let={h} label="Turns" sort={:occurrences} align="right">
          {delimit(h.occurrences)}
        </:col>
        <:col :let={h} label="Sessions" sort={:sessions} align="right">
          {delimit(h.sessions)}
        </:col>
        <:col
          :let={h}
          label={Terms.measure(:spend)}
          sort={& &1.spend.period_usd}
          field={:spend}
          align="right"
          class="is-num"
        >
          <.money amount={h.spend.period_usd} unpriced={is_nil(h.spend.period_usd)} />
          <span :if={spend_parts(h.spend)} class="block text-xs text-base-content/60">
            {spend_parts(h.spend)}
          </span>
        </:col>
      </.live_component>
    </.panel>
    """
  end

  attr :recurrence, :map, default: nil
  attr :totals, :map, default: nil
  attr :sort, :atom, required: true
  attr :clusters, :list, default: nil
  attr :twice, :map, default: nil
  attr :twice_admitted, :any, required: true
  attr :dropped, :list, required: true
  attr :filter, Filter, required: true
  attr :reader, :any, required: true

  defp repeats_view(assigns) do
    ~H"""
    <div :if={@totals} class="ix-stats">
      <%!-- drill: none — a total over the repeated-task table beneath --%>
      <.stat id="repeats-runs" label="Repeat runs" icon="hero-arrow-path" tone={:hero}>
        <:info label="About repeat runs">
          Turns after the first in every exactly repeated task: counts, never a price.
        </:info>
        <.metric_number value={@totals.repeats} />
      </.stat>
      <%!-- drill: none — a total over the repeated-task table beneath --%>
      <.stat
        id="repeats-tokens"
        label={Terms.measure(:billed_tokens) <> " in repeats"}
        icon="hero-squares-2x2"
      >
        <:info label="About tokens in repeats">
          Input plus output of every request in the repeated turns, not a saving.
        </:info>
        <.token_count count={@totals.tokens} compact />
      </.stat>
    </div>

    <.panel_skeleton :if={is_nil(@recurrence)} id="recurrence-loading" title="Repeated tasks" />
    <.panel
      :if={@recurrence}
      viz={if @recurrence.groups != [], do: "recurrence-viz"}
      id="repeated-tasks"
      title="Repeated tasks"
      subtitle="Identical opening text"
    >
      <:info label="About repeated tasks">
        Turns whose first real user message is byte-identical. Repeats are runs after the first;
        token figures count the repeated turns, not a saving. Harness rows were written by a coding
        tool, not a person.
      </:info>
      <:actions>
        <span id="recurrence-method" class="badge badge-ghost badge-sm">exact repeat</span>
        <span id="recurrence-total" class="badge badge-ghost badge-sm tabular-nums">
          top {delimit(length(shown_tasks(@recurrence, @sort)))} of {delimit(@recurrence.total)}
        </span>
        <div class="ix-window" role="group" aria-label="Order tasks by">
          <button
            :for={sort <- sorts()}
            id={"recurrence-sort-#{sort}"}
            type="button"
            phx-click="sort"
            phx-value-sort={sort}
            aria-pressed={to_string(@sort == sort)}
          >
            {sort_label(sort)}
          </button>
        </div>
      </:actions>
      <div
        :if={@recurrence.groups == []}
        id="recurrence-empty"
        class="px-4 py-6 text-sm text-base-content/60"
      >
        No exactly repeated tasks recorded.
      </div>
      <.viz :if={@recurrence.groups != []} panel_toggle id="recurrence-viz" class="px-4 py-3">
        <:chart>
          <Charts.bar
            id="recurrence-bars"
            unit={:count}
            label="Repeats per task"
            rows={recurrence_bars(shown_tasks(@recurrence, @sort), @filter, @reader)}
          />
        </:chart>
        <:table>
          <.live_component
            module={DataTable}
            id="recurrence-report"
            rows={shown_tasks(@recurrence, @sort)}
            row_id={&recurrence_key/1}
            row_drill={&recurrence_href(&1, @filter, @reader)}
            sort={{:repeats, :desc}}
          >
            <:col
              :let={row}
              label="Task"
              sort={&String.downcase(recurrence_label(&1))}
              field={:task}
            >
              <span class="block max-w-md truncate">{recurrence_label(row)}</span>
            </:col>
            <:col :let={row} label="Reach" sort={:reach} field={:reach}>
              <span class="flex flex-wrap items-center gap-1">
                <span class="badge badge-ghost badge-sm">{reach_label(row)}</span>
                <span
                  :if={row.harness}
                  class="badge badge-ghost badge-sm whitespace-nowrap"
                  title="A coding tool wrote this text, not a person"
                >
                  harness · {humanize_kind(row.harness)}
                </span>
              </span>
            </:col>
            <:col :let={row} label="Repeats" sort={:repeats} align="right" class="tabular-nums">
              {delimit(row.repeats)}
            </:col>
            <:col
              :let={row}
              label="People"
              sort={&(people_count(&1) || -1)}
              field={:people}
              align="right"
              class="tabular-nums"
            >
              {delimit(people_count(row))}
            </:col>
            <:col :let={row} label="Sessions" sort={:sessions} align="right" class="tabular-nums">
              {delimit(row.sessions)}
            </:col>
            <:col
              :let={row}
              label={Terms.measure(:billed_tokens) <> " in repeats"}
              sort={:tokens}
              align="right"
            >
              <.token_count count={row.tokens} />
            </:col>
            <:col :let={row} label="First seen" sort={:first_seen} field={:first_seen}>
              <span class="whitespace-nowrap">{seen(row.first_seen)}</span>
            </:col>
            <:col
              :let={row}
              label={Terms.measure(:last_activity)}
              sort={:last_seen}
              field={:last_seen}
            >
              <span class="whitespace-nowrap">{seen(row.last_seen)}</span>
            </:col>
          </.live_component>
        </:table>
      </.viz>
      <.disclosure id="recurrence-method-rules" summary="How repeats are found" class="mx-4 mb-3">
        <.fact_list>
          <:item label="Unit">a turn: one user message and what it triggered</:item>
          <:item label="Key">first real text block, matched byte for byte</:item>
          <:item label="Counted">groups of two or more turns</:item>
          <:item label="Too slight" hint="turns left out">
            {delimit(@recurrence.excluded.trivial)} · under {Insights.min_task_chars()} characters, or a bare "ok", "yes", "continue"
          </:item>
          <:item label="Harness markup" hint="turns left out">
            {delimit(@recurrence.excluded.harness)} · IDE, hook and compaction text is skipped to the next block
          </:item>
          <:item label="Slash commands" hint="turns left out">
            {delimit(@recurrence.excluded.command)}
          </:item>
          <:item label="Not retained" hint="turns left out">
            {delimit(@recurrence.excluded.unverifiable)} · text not stored, so not verifiable
          </:item>
          <:item label="Reach">two or more people is shared; one is personal</:item>
          <:item label={Terms.measure(:billed_tokens)}>
            input plus output of every request in the repeated turns
          </:item>
          <:item label="Window">
            {Filters.window_short(@filter)}, one scope for turns and tokens
          </:item>
          <:item label="Left out in all">{delimit(excluded_total(@recurrence))} turns</:item>
        </.fact_list>
      </.disclosure>
    </.panel>

    <.panel_skeleton :if={is_nil(@clusters)} id="clusters-loading" title="Commonality clusters" />
    <.panel
      :if={@clusters}
      viz={if @clusters != [], do: "clusters-viz"}
      id="commonality-clusters"
      title="Commonality clusters"
      subtitle="Similar summaries"
    >
      <:info label="About commonality clusters">
        One method per read: embedding clusters when the local embedder has run, otherwise an
        approximate word-overlap fold. Exploratory: a cluster often mixes different tasks written
        alike, and Candidates does not use clusters.
      </:info>
      <:actions>
        <%!-- A method is a category, not an outcome: a neutral chip either way. --%>
        <span :if={@clusters != []} id="clusters-method" class="badge badge-ghost badge-sm">
          {if approximate?(@clusters), do: "approximate", else: "embedding"}
        </span>
      </:actions>
      <div :if={@clusters == []} id="clusters-empty" class="px-4 py-6 text-sm text-base-content/60">
        Nothing labeled yet.
      </div>
      <.viz :if={@clusters != []} panel_toggle id="clusters-viz" class="px-4 py-3">
        <:chart>
          <Charts.bar
            id="clusters-bars"
            unit={:count}
            label="Turns per cluster"
            rows={cluster_bars(@clusters, @filter, @reader)}
          />
        </:chart>
        <:table>
          <.live_component
            module={DataTable}
            id="insight-clusters"
            rows={clusters_indexed(@clusters)}
            row_id={fn {_cluster, index} -> index end}
            row_drill={fn {cluster, _index} -> cluster_href(cluster, @filter, @reader) end}
            sort={{:turns, :desc}}
          >
            <:col
              :let={{cluster, _index}}
              label="Representative summary"
              sort={fn {cluster, _index} -> String.downcase(cluster.summary || "") end}
              field={:summary}
            >
              <span class="block max-w-md truncate">{cluster.summary}</span>
            </:col>
            <:col :let={{cluster, _index}} label="Method">
              <span class="badge badge-ghost badge-sm">{cluster_method(cluster)}</span>
            </:col>
            <:col
              :let={{cluster, _index}}
              label="Turns"
              sort={fn {cluster, _index} -> cluster.turns end}
              field={:turns}
              align="right"
              class="tabular-nums"
            >
              {delimit(cluster.turns)}
            </:col>
          </.live_component>
        </:table>
      </.viz>
    </.panel>

    <.panel_skeleton :if={is_nil(@twice)} id="twice-loading" title="Work done twice" />
    <.panel
      :if={@twice}
      viz="twice-viz"
      id="work-done-twice"
      title="Work done twice"
      subtitle="Byte-identical tool calls"
    >
      <:info label="About work done twice">
        Matching is byte-exact, so zero loops is not evidence of no loops: a repeat whose arguments
        drift is not counted. Loops and fan-out are separate findings.
        <span :if={@dropped != []} class="block">
          Not carried to this report: {Enum.join(@dropped, ", ")}.
        </span>
      </:info>
      <:actions>
        <span id="twice-method" class="badge badge-ghost badge-sm">byte-identical call</span>
      </:actions>
      <.viz panel_toggle id="twice-viz" class="px-4 py-3">
        <:chart>
          <Charts.bar
            id="twice-bars"
            unit={:tokens}
            label="Result tokens in repeated calls"
            rows={twice_bars(@twice)}
          />
        </:chart>
        <:table>
          <%!-- sort: none — two fixed rows, loops then fan-out --%>
          <%!-- drill: none — a duplicate is a property of a tool call; the query surface has no tool-call entity to narrow to --%>
          <table id="twice-table" class="table table-sm">
            <thead>
              <tr>
                <th scope="col">Kind</th>
                <th scope="col">Method</th>
                <th scope="col" class="text-right">Calls</th>
                <th scope="col" class="text-right">Result tokens</th>
                <th scope="col" class="text-right">Re-sent</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={{key, label, finding} <- twice_rows(@twice)} id={"twice-#{key}"}>
                <td class="font-medium">
                  {label}
                  <.info :if={key == "loops"} label="About loops">
                    One agent made the same call twice and got the same answer, with the first
                    answer still in its prompt.
                    <span :if={@twice.loops.uncounted > 0} class="block">
                      {delimit(@twice.loops.uncounted)} result(s) not yet counted by the
                      tokenizer; the token figure is a floor.
                    </span>
                  </.info>
                  <.info :if={key == "fan_out"} label="About fan-out">
                    Several agents in one session each made the same call. Nobody looped, but the
                    session paid every time.
                    <span :if={@twice.max_agents > 1} class="block">
                      Widest: {delimit(@twice.max_agents)} agents on one call, across {delimit(
                        @twice.signatures
                      )} signature(s).
                    </span>
                  </.info>
                </td>
                <td><span class="badge badge-ghost badge-sm">byte-identical call</span></td>
                <td class="text-right tabular-nums">{delimit(finding.calls)}</td>
                <td class="text-right"><.token_count count={finding.tokens} /></td>
                <td class="text-right"><.token_count count={finding.resent} /></td>
              </tr>
            </tbody>
          </table>
        </:table>
      </.viz>
      <details
        :for={{kind, label, finding} <- twice_rows(@twice)}
        id={"twice-evidence-#{kind}"}
        class="border-t border-base-300 px-4 py-3"
      >
        <summary class="cursor-pointer text-sm font-medium">
          {label}: inspect {delimit(finding.calls)} repeated calls
        </summary>
        <p class="my-2 text-xs text-muted">
          Most recent 100 matching calls · open a call to inspect its conversation.
        </p>
        <p :if={@twice.examples[twice_kind(kind)] == []} class="py-3 text-sm text-muted">
          No matching calls in this scope.
        </p>
        <.live_component
          :if={@twice.examples[twice_kind(kind)] != []}
          module={DataTable}
          id={"twice-calls-#{kind}"}
          rows={@twice.examples[twice_kind(kind)]}
          row_id={& &1.id}
          row_drill={
            &Drill.to(
              {:session, &1.session_id, call: &1.id},
              twice_ctx(@reader, @twice_admitted)
            )
          }
        >
          <:col :let={call} label="Tool" sort={:tool}>{call.tool}</:col>
          <:col :let={call} label="Session" sort={:session_id}>
            <.short_id value={call.session_id} />
          </:col>
          <:col :let={call} label="Agent" sort={:agent_id}>
            <.short_id value={call.agent_id} />
          </:col>
          <:col :let={call} label="Request" sort={:request_id}>
            <.short_id
              id={"twice-call-#{call.id}-request"}
              value={call.request_id}
              href={Drill.to({:request, call.request_id}, twice_ctx(@reader, @twice_admitted))}
            />
          </:col>
          <:col :let={call} label="Result tokens" sort={:tokens} align="right">
            <.token_count count={call.tokens} />
          </:col>
        </.live_component>
      </details>
    </.panel>
    """
  end

  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end
end
