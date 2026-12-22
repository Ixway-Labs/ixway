defmodule IxwayWeb.EfficiencyLive do
  @moduledoc """
  Scoped efficiency findings, their versioned definitions and human review.

  Reads and commands go through `Ixway.Efficiency` with the current caller.
  Evidence stays on this scoped surface rather than linking to deployment-wide
  legacy pages. The shared authorization hook withdraws held results when
  access or disclosure changes; the context checks each subsequent read too.
  """
  use IxwayWeb, :live_view

  import IxwayWeb.ClipboardComponents, only: [copy_block: 1]

  import IxwayWeb.EfficiencyLive.Details

  alias Ixway.{Efficiency, Workspace}
  alias Ixway.Efficiency.Method
  alias Ixway.Query.Filter

  alias IxwayWeb.{AccessPolicy, Drill, Filters, FindingsOverview, ScopeLine, TimeText}

  @filter_keys ~w(project_id status type principal)

  # The list's window, through the shared codec. With none in the URL it is
  # 30d, the whole retained span the page always showed; a window reaching
  # past what is retained reads that default instead.
  @window_opts [entity: :requests, default_window: :month]

  defp blank_filter, do: Map.new(@filter_keys, &{&1, ""})

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Findings",
       loading?: true,
       type_labels: Efficiency.type_labels(),
       detail: nil,
       issue_detail: nil,
       retry_issue_id: nil,
       issue_review_form: to_form(%{}, as: "issue_review"),
       evidence: nil,
       drill_admitted: MapSet.new(),
       overview_admitted: MapSet.new(),
       reader: AccessPolicy.link_admission(socket.assigns.current_scope),
       waste_href:
         Drill.to({:waste, Filter.new(:requests)}, %{
           via: :efficiency,
           reader: AccessPolicy.link_admission(socket.assigns.current_scope)
         }),
       people: [],
       prompt_preview: nil,
       error: nil,
       findings_count: 0,
       read_at: nil,
       overview: nil,
       coverage: nil,
       coverage_unavailable: false,
       scans_count: 0,
       schedule_form: to_form(%{}, as: "schedule"),
       projects: Workspace.projects(socket.assigns.current_scope),
       filter_form: to_form(blank_filter(), as: "filter"),
       window: default_window(),
       presets: FindingsOverview.presets(Filters.org_presets()),
       review_form: to_form(%{}, as: "review"),
       compare_form: to_form(%{}, as: "comparison")
     )
     |> stream(:scans, [])
     |> stream(:findings, [], dom_id: &finding_dom_id/1)
     |> stream(:definitions, [], dom_id: &definition_id/1)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> assign(:retry_issue_id, nil)
     |> assign(:page_title, page_name(socket.assigns.live_action))
     |> assign(:via, origin(params, socket))
     |> assign(:window, window(params))
     |> load(params)}
  end

  defp window(params),
    do:
      FindingsOverview.retained(Filters.parse(params, [:window], @window_opts), default_window())

  defp default_window, do: Filters.parse(%{}, [:window], @window_opts)

  # The bounds the findings reader takes. 30d is the whole retained span,
  # read unbounded exactly as before the picker, so its figures do not move.
  defp bounds(%Filter{time_range: %{window: :month}}), do: nil

  defp bounds(window) do
    %{from: from, to: to} = Filters.period_bounds(window)
    {from, to}
  end

  # One finding or issue is an entity page, opened in the space it was
  # drilled from (ADR-0216); the list is Organization's own.
  defp origin(params, socket) do
    if list_params?(params),
      do: nil,
      else: Drill.origin(Filters.via(params), :efficiency, socket.assigns.current_scope)
  end

  # The nav's tab label is the page's name (shell_test): the library is its own page.
  defp page_name(:library), do: "Library"
  defp page_name(_action), do: "Findings"

  # The library is its own tab in the Findings group; a finding is not.
  defp nav_id(:library), do: :library
  defp nav_id(_action), do: :efficiency

  @impl true
  def handle_async(:read, {:ok, result}, socket) do
    {:noreply, socket |> assign(:loading?, false) |> apply_read(result)}
  end

  def handle_async(:read, {:exit, _reason}, socket) do
    {:noreply, socket |> assign(:loading?, false) |> unavailable()}
  end

  @impl true
  def handle_event(event, params, socket) do
    dispatch_event(event, params, assign(socket, :prompt_preview, nil))
  end

  defp dispatch_event("preview_prompt", %{"kind" => kind, "id" => id}, socket)
       when kind in ["type", "issue", "finding"] and is_binary(id) and byte_size(id) in 1..200 do
    context_kind = %{"type" => :type, "issue" => :issue, "finding" => :finding}[kind]

    case Efficiency.improvement_prompt(socket.assigns.current_scope, context_kind, id) do
      {:ok, preview} ->
        {:noreply, assign(socket, prompt_preview: preview, error: nil)}

      {:error, :forbidden} ->
        {:noreply,
         assign(socket, :error, "Prompt export is unavailable with your current access.")}

      {:error, _} ->
        {:noreply, assign(socket, :error, "This improvement prompt is unavailable.")}
    end
  end

  defp dispatch_event("preview_prompt", _params, socket),
    do: {:noreply, assign(socket, :error, "This improvement prompt is unavailable.")}

  defp dispatch_event("dismiss_prompt", _params, socket), do: {:noreply, socket}

  defp dispatch_event("filter", %{"filter" => params} = form, socket) when is_map(params) do
    filters =
      params
      |> IxwayWeb.TableFilters.normalize(@filter_keys)
      |> Map.merge(Filters.to_params(form, [:window], @window_opts))

    {:noreply, push_patch(socket, to: ~p"/efficiency?#{filters}")}
  end

  defp dispatch_event("scan", _params, socket) do
    project_id = single_project(socket.assigns.filter_form.params["project_id"])

    case Efficiency.enqueue_all(socket.assigns.current_scope, project_id) do
      {:ok, _jobs} ->
        {:noreply,
         socket
         |> load(socket.assigns.filter_form.params)
         |> put_flash(:info, "Background scan queued. Refresh to follow its progress.")}

      {:error, _reason} ->
        {:noreply,
         assign(
           socket,
           :error,
           "Select an authorized project and sign in again if needed to scan."
         )}
    end
  end

  defp dispatch_event("schedule", %{"schedule" => %{"enabled" => enabled} = params}, socket)
       when enabled in ["true", "false"] do
    project_id = single_project(socket.assigns.filter_form.params["project_id"])

    case Efficiency.configure_schedule(socket.assigns.current_scope, project_id,
           enabled: enabled == "true",
           expected_revision: revision(params["expected_revision"])
         ) do
      {:ok, _schedule} ->
        message =
          if enabled == "true",
            do: "Recurring scans enabled. Initial backfill queued.",
            else: "Recurring scans paused."

        {:noreply, socket |> load(socket.assigns.filter_form.params) |> put_flash(:info, message)}

      {:error, :conflict} ->
        {:noreply,
         assign(
           socket,
           :error,
           "Another change updated this schedule. Refresh before submitting again."
         )}

      {:error, _} ->
        {:noreply,
         assign(
           socket,
           :error,
           "Recurring scans require current project management authority, full project visibility and recent authentication."
         )}
    end
  end

  defp dispatch_event("refresh", _params, socket),
    do: {:noreply, load(socket, socket.assigns.filter_form.params)}

  defp dispatch_event("reload_issue", _params, %{assigns: %{retry_issue_id: id}} = socket)
       when is_binary(id), do: {:noreply, load(socket, %{"issue" => id})}

  defp dispatch_event(
         "issue_review",
         %{"issue_review" => params},
         %{assigns: %{issue_detail: detail}} = socket
       )
       when not is_nil(detail) and is_map(params) do
    attrs = %{
      expected_revision: revision(params["expected_revision"]),
      evidence_revision: detail.review_evidence_revision,
      status: params["status"],
      rationale: params["rationale"],
      remediation_ref: params["remediation_ref"]
    }

    case Efficiency.review_issue(socket.assigns.current_scope, detail.issue.id, attrs) do
      {:ok, _issue} ->
        {:noreply,
         socket
         |> load(%{"issue" => detail.issue.id})
         |> put_flash(
           :info,
           "Finding group review saved. Existing finding reviews are preserved; resolution does not certify savings."
         )}

      {:error, reason} ->
        error =
          if reason in [:conflict, :evidence_changed],
            do:
              "Another review or new evidence changed this finding group. Reload before submitting again.",
            else: command_error(reason)

        {:noreply,
         socket
         |> unavailable()
         |> assign(error: error, retry_issue_id: detail.issue.id)}
    end
  end

  defp dispatch_event("review", %{"review" => params}, %{assigns: %{detail: detail}} = socket)
       when not is_nil(detail) and is_map(params) do
    attrs = %{
      expected_revision: revision(params["expected_revision"]),
      status: params["status"],
      rationale: params["rationale"],
      remediation_ref: params["remediation_ref"]
    }

    case Efficiency.review(socket.assigns.current_scope, detail.finding.id, attrs) do
      {:ok, _finding} ->
        {:noreply,
         socket
         |> load(%{"id" => detail.finding.id})
         |> put_flash(:info, "Review saved. Resolution does not certify savings.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:review_form, to_form(params, as: "review"))
         |> assign(:error, command_error(reason))}
    end
  end

  defp dispatch_event(
         "compare",
         %{"comparison" => params},
         %{assigns: %{detail: detail}} = socket
       )
       when not is_nil(detail) and is_map(params) do
    attrs = %{
      expected_revision: revision(params["expected_revision"]),
      later_finding_id: params["later_finding_id"],
      rationale: params["rationale"]
    }

    case Efficiency.compare(socket.assigns.current_scope, detail.finding.id, attrs) do
      {:ok, _comparison} ->
        {:noreply, load(socket, %{"id" => detail.finding.id})}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:compare_form, to_form(params, as: "comparison"))
         |> assign(:error, command_error(reason))}
    end
  end

  defp dispatch_event("evidence", %{"id" => id}, %{assigns: %{detail: detail}} = socket)
       when not is_nil(detail) do
    {:noreply, load(socket, %{"id" => detail.finding.id}, evidence: id)}
  end

  defp dispatch_event(_event, _params, socket),
    do:
      {:noreply,
       assign(socket, :error, "This form could not be submitted. Reload and try again.")}

  # The reads run in a task so the page frame, filters and heading render at
  # once. A newer `start_async(:read, …)` replaces the current ref and
  # LiveView drops a result whose ref is stale, so an earlier request cannot
  # overwrite a later one.
  defp load(socket, params, opts \\ []) do
    scope = socket.assigns.current_scope
    action = socket.assigns.live_action
    bounds = bounds(socket.assigns.window)

    socket
    |> assign(:prompt_preview, nil)
    |> assign(:loading?, true)
    |> assign_filter_form(action, params)
    |> start_async(:read, fn -> read(scope, action, params, opts[:evidence], bounds) end)
  end

  defp assign_filter_form(socket, action, params) when action != :library do
    if list_params?(params) do
      assign(
        socket,
        :filter_form,
        to_form(Map.new(@filter_keys, &{&1, params[&1] || ""}), as: "filter")
      )
    else
      socket
    end
  end

  defp assign_filter_form(socket, _action, _params), do: socket

  defp list_params?(%{"id" => _}), do: false
  defp list_params?(%{"issue" => id}) when is_binary(id) and id != "", do: false
  defp list_params?(_params), do: true

  # The evidence is the page's lead: the reader's choice when they made one,
  # otherwise the first retained copy, read through the same policy gate. A
  # default that cannot be read is simply not shown; a chosen one says so.
  defp evidence(scope, id, _detail, chosen) when is_binary(chosen),
    do: Efficiency.evidence(scope, id, chosen)

  defp evidence(scope, id, detail, nil) do
    with %{id: occurrence_id} <- preview_occurrence(detail),
         {:ok, _} = read <- Efficiency.evidence(scope, id, occurrence_id) do
      read
    else
      _ -> nil
    end
  end

  defp read(scope, :library, _params, _evidence, _bounds),
    do: {:library, Efficiency.library(scope)}

  # A finding's detail and the evidence being opened on it are read together,
  # so the detail the evidence is shown beside is the one it was read under.
  defp read(scope, _action, %{"id" => id}, evidence_id, _bounds) do
    case Efficiency.get(scope, id) do
      {:ok, detail} = found ->
        {:finding, found, evidence(scope, id, detail, evidence_id)}

      error ->
        {:finding, error, nil}
    end
  end

  defp read(scope, _action, %{"issue" => id}, _evidence, _bounds)
       when is_binary(id) and id != "",
       do: {:issue, Efficiency.issue(scope, id)}

  defp read(scope, _action, params, _evidence, bounds) do
    params = IxwayWeb.TableFilters.normalize(params, @filter_keys)
    project_id = params["project_id"]

    opts = [
      project_id: blank_nil(project_id),
      status: blank_nil(params["status"] || ""),
      type_id: known_type(params["type"]),
      principal_id: blank_nil(params["principal"] || ""),
      bounds: bounds,
      limit: 50
    ]

    case Efficiency.findings_page(scope, opts) do
      {:ok, %{issues: findings, overview: overview}} ->
        people = Efficiency.people(scope, project_id: opts[:project_id])

        {:list, {:ok, findings}, project_coverage(scope, single_project(project_id)), overview,
         people}

      {:error, _} = error ->
        {:list, error, nil, nil, []}
    end
  end

  defp known_type(type) do
    type
    |> IxwayWeb.TableFilters.values()
    |> Enum.filter(&(&1 in Method.type_ids()))
    |> IxwayWeb.TableFilters.compact()
  end

  defp single_project(value) do
    case IxwayWeb.TableFilters.values(value) do
      [id] -> id
      _ -> nil
    end
  end

  defp project_coverage(_scope, nil), do: nil
  defp project_coverage(scope, project_id), do: Efficiency.coverage(scope, project_id)

  defp apply_read(socket, {:library, {:ok, definitions}}) do
    socket
    |> assign(detail: nil, issue_detail: nil, evidence: nil, error: nil)
    |> stream(:definitions, definitions, reset: true)
  end

  defp apply_read(socket, {:finding, {:ok, detail}, evidence}) do
    socket
    |> assign(
      detail: detail,
      issue_detail: nil,
      evidence: nil,
      error: nil,
      drill_admitted: occurrences_admitted(socket.assigns.current_scope, detail)
    )
    |> apply_evidence(evidence)
    |> assign(
      :review_form,
      to_form(
        %{
          "expected_revision" => detail.finding.review_revision,
          "status" => "reviewed",
          "rationale" => "",
          "remediation_ref" => ""
        },
        as: "review"
      )
    )
    |> assign(
      :compare_form,
      to_form(
        %{
          "expected_revision" => detail.finding.review_revision,
          "later_finding_id" => "",
          "rationale" => ""
        },
        as: "comparison"
      )
    )
  end

  defp apply_read(socket, {:issue, {:ok, detail}}) do
    socket
    |> assign(
      issue_detail: detail,
      detail: nil,
      evidence: nil,
      error: nil,
      retry_issue_id: nil
    )
    |> assign(
      :issue_review_form,
      to_form(
        %{
          "expected_revision" => detail.issue.review_revision,
          "evidence_revision" => detail.review_evidence_revision,
          "status" => "reviewed",
          "rationale" => "",
          "remediation_ref" => ""
        },
        as: "issue_review"
      )
    )
  end

  defp apply_read(socket, {:list, {:ok, findings}, coverage, overview, people}) do
    socket
    |> assign(
      overview: overview,
      overview_admitted: FindingsOverview.admitted(socket.assigns.current_scope, overview),
      people: people,
      detail: nil,
      issue_detail: nil,
      evidence: nil,
      error: nil,
      findings_count: finding_count(overview, findings),
      read_at: DateTime.utc_now()
    )
    |> stream(:findings, group_by_type(findings), reset: true)
    |> apply_coverage(coverage)
  end

  defp apply_read(socket, _unavailable), do: unavailable(socket)

  # The sessions and requests a finding's occurrences sit in, narrowed to those
  # whose page admits the reader (`AccessPolicy.admitted_details/2`). A finding
  # about the reader can still name a session someone else also worked in.
  defp occurrences_admitted(scope, detail) do
    refs =
      for occurrence <- detail.occurrences,
          ref <- [{:session, occurrence.session_id}, {:request, occurrence.request_id}],
          elem(ref, 1),
          do: ref

    AccessPolicy.admitted_details(scope, refs)
  end

  # Findings of one type sit together under a header row that names the type,
  # so the rows themselves can say which project, audience and period they are
  # about instead of repeating the type's one generic title.
  defp group_by_type(findings) do
    findings
    |> Enum.map(& &1.type_id)
    |> Enum.uniq()
    |> Enum.flat_map(fn type_id ->
      group = Enum.filter(findings, &(&1.type_id == type_id))
      [%{kind: :group, type_id: type_id, count: length(group), title: hd(group).title} | group]
    end)
  end

  defp finding_dom_id(%{kind: :group, type_id: type_id}),
    do: "efficiency-group-#{dom_id(type_id)}"

  defp finding_dom_id(%{id: id}), do: "findings-#{id}"

  defp type_label(labels, type_id), do: Map.get(labels, type_id, type_id)

  # The subject a finding is about: the project, whose work (the audience the
  # recommendation is held for), and the period its evidence spans.
  defp identity(projects, issue) do
    "#{project_label(projects, issue.project_id)} · #{issue.scope_label} · #{period(issue)}"
  end

  # The list narrowed to one type, keeping the other filters and the window.
  defp type_href(type_id, params, window) do
    filters =
      params
      |> Map.take(@filter_keys)
      |> Map.put("type", type_id)
      |> Map.reject(fn {_key, value} -> value in ["", nil] end)
      |> Map.merge(Filters.encode(window, @window_opts))

    ~p"/efficiency?#{filters}"
  end

  defp owner_label(%{owner: %{name: name}}), do: name
  defp owner_label(_issue), do: "—"

  defp period(%{first_seen_at: first, last_seen_at: last}) do
    case {day(first), day(last)} do
      {nil, nil} -> "—"
      {day, day} -> day
      {first, nil} -> "from #{first}"
      {nil, last} -> "to #{last}"
      {first, last} -> "#{first} – #{last}"
    end
  end

  defp day(nil), do: nil

  defp day(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> day(at)
      _ -> nil
    end
  end

  defp day(value), do: TimeText.format(value, :date)

  defp apply_evidence(socket, nil), do: socket

  defp apply_evidence(socket, {:ok, evidence}),
    do: assign(socket, evidence: evidence, error: nil)

  defp apply_evidence(socket, {:error, _}),
    do: assign(socket, evidence: nil, error: "Evidence is unavailable.")

  defp apply_coverage(socket, nil) do
    socket
    |> assign(coverage: nil, coverage_unavailable: false, scans_count: 0)
    |> stream(:scans, [], reset: true)
  end

  defp apply_coverage(socket, {:ok, coverage}) do
    schedule = coverage.schedule
    active = schedule_active?(schedule)
    expected = if schedule, do: schedule.revision, else: 0

    socket
    |> assign(
      coverage: Map.delete(coverage, :scans),
      coverage_unavailable: false,
      scans_count: length(coverage.scans)
    )
    |> assign(
      :schedule_form,
      to_form(%{"enabled" => to_string(not active), "expected_revision" => expected},
        as: "schedule"
      )
    )
    |> stream(:scans, coverage.scans, reset: true)
  end

  defp apply_coverage(socket, {:error, _}) do
    socket
    |> assign(coverage: nil, coverage_unavailable: true, scans_count: 0)
    |> stream(:scans, [], reset: true)
  end

  defp schedule_active?(nil), do: false
  defp schedule_active?(schedule), do: schedule.enabled and schedule.authorized

  defp schedule_state(nil), do: "Not enabled"
  defp schedule_state(%{enabled: false}), do: "Paused"
  defp schedule_state(%{authorized: false}), do: "Stopped: authorization unavailable"
  defp schedule_state(_schedule), do: "Enabled"

  defp scan_state(%{status: status, last_error: error})
       when status in ["pending", "running"] and not is_nil(error),
       do: "incomplete: last attempt failed"

  defp scan_state(scan), do: state(scan.status)

  defp unavailable(socket) do
    socket
    |> assign(
      detail: nil,
      issue_detail: nil,
      retry_issue_id: nil,
      evidence: nil,
      prompt_preview: nil,
      error: "This finding or project is unavailable with your current access.",
      findings_count: 0,
      coverage: nil,
      coverage_unavailable: false,
      scans_count: 0
    )
    |> stream(:findings, [], reset: true)
    |> stream(:scans, [], reset: true)
    |> stream(:definitions, [], reset: true)
  end

  defp command_error(:conflict),
    do: "Another review changed this finding. Reload before submitting again."

  defp command_error(:incomplete_evidence),
    do:
      "This finding group has incomplete evidence. A unified review is unavailable until the full evidence can be reviewed."

  defp command_error(:invalid_comparison),
    do:
      "Choose a later finding on the same project and connection, and record a remediation reference first."

  defp command_error(:invalid_review),
    do: "Choose a review state and provide a rationale. Check the remediation reference."

  defp command_error(_),
    do: "This action is unavailable. Check your current access and sign in again if needed."

  defp revision(value) when is_integer(value), do: value

  defp revision(value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} -> number
      _ -> nil
    end
  end

  defp revision(_), do: nil
  defp blank_nil(""), do: nil
  defp blank_nil(value), do: value

  defp definition_id(definition),
    do: "definition-#{definition["type_id"]}-#{definition["type_version"]}"

  defp project_label(projects, id),
    do:
      Enum.find_value(projects, "Project", fn project -> if project.id == id, do: project.name end)

  # The true count when the overview has one, so the heading agrees with the
  # Findings tile; the listed finding groups otherwise.
  defp finding_count(%{totals: %{findings: n}}, _findings) when is_integer(n),
    do: n

  defp finding_count(_overview, findings), do: length(findings)

  # The list reads the window in the URL; the library's definitions take no
  # window, and a scan covers the retained history, at most thirty days.
  @covered "up to 30 retained days"

  defp scope_line(:index, window, _count, _read_at, true), do: ScopeLine.read(window, nil, nil)

  defp scope_line(:index, window, count, read_at, _loading?),
    do: ScopeLine.read(window, {count, "finding"}, read_at)

  defp scope_line(_action, _window, _count, _read_at, true),
    do: ScopeLine.read(nil, nil, nil, extra: [@covered])

  defp scope_line(:library, _window, _count, read_at, _loading?),
    do: ScopeLine.read(nil, "finding definitions", read_at, extra: [@covered])

  defp scope_line(_action, _window, _count, _read_at, _loading?), do: nil

  defp ask(:index, window),
    do: %{page: page_name(:index), window: Filters.window_short(window)}

  defp ask(action, _window), do: %{page: page_name(action)}

  defp preview_occurrence(%{content_visible: true, occurrences: occurrences}),
    do: Enum.find(occurrences, & &1.content_available)

  defp preview_occurrence(_), do: nil

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={nav_id(@live_action)}
      via={@via}
    >
      <div id="efficiency" class="mx-auto max-w-6xl space-y-6">
        <.page_heading
          title={page_name(@live_action)}
          scope={scope_line(@live_action, @window, @findings_count, @read_at, @loading?)}
          ask={ask(@live_action, @window)}
          current_scope={@current_scope}
        >
          <:info label="About efficiency findings">
            Large tool results, tool definitions and retried calls worth reviewing. Experimental
            leads: repeated exposure alone does not establish waste or recoverable savings.
            Everything here is within your access.
          </:info>
        </.page_heading>
        <p
          :if={@waste_href && @live_action != :show}
          id="efficiency-waste-link"
          class="text-sm text-muted"
        >
          Spend that was paid for and thrown away is measured separately.
          <.link navigate={@waste_href} class="link link-primary">Waste →</.link>
        </p>
        <Layouts.page_tabs :if={@live_action != :show} active={nav_id(@live_action)} />
        <p :if={@error} id="efficiency-error" role="alert" class="alert alert-error">{@error}</p>
        <button
          :if={@retry_issue_id}
          id="efficiency-reload-issue"
          phx-click="reload_issue"
          class="btn btn-sm"
        >Reload finding group</button>

        <section
          :if={@prompt_preview}
          id="efficiency-prompt-preview"
          role="region"
          aria-labelledby="efficiency-prompt-title"
          tabindex="-1"
          phx-mounted={JS.focus(to: "#efficiency-prompt-preview")}
          class="rounded-box border border-primary/40 bg-base-100 p-5 space-y-4"
        >
          <div class="flex items-start justify-between gap-3">
            <div>
              <h2 id="efficiency-prompt-title" class="text-lg font-semibold">
                {@prompt_preview.title}
              </h2>
              <p class="mt-1 text-sm text-base-content/70">
                Review the prompt, then copy it when you are ready.
              </p>
            </div>
            <button
              id="efficiency-dismiss-prompt"
              type="button"
              phx-click="dismiss_prompt"
              class="btn btn-sm btn-ghost"
              aria-label="Close improvement prompt preview"
            >Close</button>
          </div>
          <p class="text-sm text-base-content/70">
            {if @prompt_preview.context_kind == :type,
              do: "Copying includes this prompt template.",
              else: "Copying includes this authorized summary."} Paste it only into a harness you intend to share it with.
          </p>
          <.copy_block
            id="efficiency-improvement-prompt"
            value={@prompt_preview.text}
            label="improvement prompt"
            wrap
          />
          <p class="text-xs text-base-content/60">
            Template revision {@prompt_preview.template_revision} · {@prompt_preview.type_id} v{@prompt_preview.type_version}
          </p>
        </section>

        <section
          :if={@live_action == :index and is_nil(@issue_detail)}
          id="efficiency-list"
          class="space-y-4"
        >
          <.form
            for={@filter_form}
            id="efficiency-filter"
            phx-change="filter"
            class="flex flex-wrap items-end gap-3"
          >
            <div class="w-full">
              <IxwayWeb.FilterComponents.window_picker
                prefix="efficiency"
                filter={@window}
                presets={@presets}
              />
            </div>
            <input type="hidden" name="filter[project_id][]" value="" />
            <.input
              field={@filter_form[:project_id]}
              type="select"
              multiple
              label="Project"
              options={[{"All authorized projects", ""} | Enum.map(@projects, &{&1.name, &1.id})]}
            />
            <.input
              field={@filter_form[:status]}
              type="select"
              multiple
              label="Review state"
              options={[
                {"All states", ""},
                {"Open", "open"},
                {"Reviewed", "reviewed"},
                {"Dismissed", "dismissed"},
                {"Resolved", "resolved"}
              ]}
            />
            <.input
              field={@filter_form[:type]}
              type="select"
              multiple
              label="Type"
              options={[{"All types", ""} | Enum.map(@type_labels, fn {id, label} -> {label, id} end)]}
            />
            <.input
              :if={@people != []}
              field={@filter_form[:principal]}
              type="select"
              multiple
              label="Person"
              options={
                [{"Everyone", ""}, {"Shared service keys", "service"}] ++
                  Enum.map(@people, fn {id, name} -> {name, id} end)
              }
            />
            <button id="efficiency-refresh" type="button" phx-click="refresh" class="btn btn-sm">Refresh</button>
            <button
              id="efficiency-scan"
              type="button"
              phx-click="scan"
              disabled={is_nil(single_project(@filter_form.params["project_id"]))}
              class="btn btn-sm btn-primary"
              phx-disable-with="Queuing…"
            >Scan project</button>
          </.form>
          <div :if={@loading?} id="efficiency-loading" class="space-y-2" role="status">
            <span class="sr-only">Loading…</span>
            <span class="ix-skel is-label"></span>
            <span class="ix-skel"></span>
            <span class="ix-skel"></span>
          </div>
          <p
            :if={@coverage_unavailable and not @loading?}
            id="efficiency-coverage-withheld"
            class="text-sm text-base-content/60"
          >
            Project-wide scan coverage requires full project visibility. Your findings remain limited to your current access.
          </p>
          <.empty_state
            :if={@findings_count == 0 and not @loading?}
            id="efficiency-empty"
            reason={:none}
            title="No findings in this selection"
          >
            A bounded scan with no findings does not establish a clean or full-window result.
          </.empty_state>
          <FindingsOverview.overview
            :if={not @loading? and @overview != nil and @overview.examples != []}
            overview={@overview}
            via={:efficiency}
            scope="Organization"
            owners={true}
            list={false}
            reader={@reader}
            admitted={@overview_admitted}
            type_href={&type_href(&1, @filter_form.params, @window)}
          />
          <div
            :if={not @loading? and @findings_count > 0}
            class="overflow-x-auto rounded-box border border-base-300 bg-base-100"
          >
            <%!-- sort: none — grouped by finding type, ordered by recency --%>
            <table id="efficiency-findings-table" class="table table-sm">
              <caption class="px-4 py-3 text-left text-xs text-base-content/60">
                Showing up to 50 finding groups within your access.
                <.info label="About these findings">
                  Token exposure estimates the stored representation locally. Groups collect related evidence. Attribution estimates each result’s share of recorded input cost. Avoidable spend and savings remain unknown. Background scans page through a fixed window of up to 30 retained days under current policy.
                </.info>
              </caption>
              <thead>
                <tr>
                  <th scope="col">Finding group</th>
                  <th scope="col">Owner</th>
                  <th scope="col" class="text-right">Findings / requests</th>
                  <th scope="col" class="text-right">Est. token exposure</th>
                  <th scope="col" class="text-right">
                    Attributable input cost <.basis_marker kind={:estimated} class="badge-xs" />
                  </th>
                  <th scope="col">First / last seen</th>
                  <th scope="col">Review</th>
                </tr>
              </thead>
              <tbody id="efficiency-findings" phx-update="stream">
                <%!-- One pass keeps each type's header directly above its own rows. --%>
                <%= for {dom_id, issue} <- @streams.findings do %>
                  <tr
                    :if={Map.get(issue, :kind) == :group}
                    id={dom_id}
                    class="bg-base-200/60"
                  >
                    <td colspan="7" class="text-xs">
                      <span class="font-semibold">{type_label(@type_labels, issue.type_id)}</span>
                      <span class="text-base-content/60">
                        · {issue.title}
                      </span>
                    </td>
                  </tr>
                  <tr
                    :if={Map.get(issue, :kind) != :group}
                    id={dom_id}
                  >
                    <td>
                      <.link
                        data-row-link
                        navigate={Drill.to({:issue, issue.id}, %{via: :efficiency})}
                        class="font-medium link link-hover"
                      >{identity(@projects, issue)}</.link>
                      <p :if={partial_coverage?(issue.coverage)} class="mt-2 text-xs text-warning">
                        Partial evidence within your current access.
                      </p>
                      <p :if={issue.evidence_changed} class="mt-2 text-xs text-warning">
                        Evidence changed since this review.
                      </p>
                    </td>
                    <td class="whitespace-nowrap text-sm">{owner_label(issue)}</td>
                    <td class="text-right tabular-nums whitespace-nowrap">
                      <div>
                        {metric(issue, "example_count")} {if issue.metrics["example_count"] == 1,
                          do: "finding",
                          else: "findings"}
                      </div>
                      <div>
                        {metric(issue, "distinct_requests")} {if issue.metrics["distinct_requests"] ==
                                                                   1,
                                                                 do: "request",
                                                                 else: "requests"}
                      </div>
                    </td>
                    <td class="efficiency-issue-exposure text-right tabular-nums">
                      <.token_exposure metrics={issue.metrics} />
                      <div class="mt-1 text-xs text-base-content/60">
                        {bytes(issue.metrics["stored_byte_occurrences"])} stored bytes
                      </div>
                    </td>
                    <td class="efficiency-issue-input-cost text-right tabular-nums">
                      <.attributable_cost metrics={issue.metrics} contextual />
                    </td>
                    <td class="whitespace-nowrap text-xs text-base-content/70">
                      <div>First: {stamp_at(issue.first_seen_at)}</div>
                      <div>Last: {stamp_at(issue.last_seen_at)}</div>
                    </td>
                    <td>
                      <FindingsOverview.review_badge state={issue.review_state} />
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
          <details
            :if={not @loading? && @coverage}
            id="efficiency-project-coverage"
            class="rounded-box border border-base-300 bg-base-100 p-5 space-y-4"
          >
            <summary class="cursor-pointer font-semibold">Project scans and schedule</summary>
            <div class="flex flex-wrap items-start justify-between gap-4">
              <div>
                <h2 class="font-semibold">Project scan coverage</h2>
                <p id="efficiency-schedule-status" class="mt-1 text-sm">
                  Recurring scans: {schedule_state(@coverage.schedule)}
                </p>
              </div>
              <.form
                :if={@coverage.can_manage}
                for={@schedule_form}
                id="efficiency-schedule"
                phx-submit="schedule"
              >
                <.input field={@schedule_form[:enabled]} type="hidden" />
                <.input field={@schedule_form[:expected_revision]} type="hidden" />
                <button
                  id="efficiency-schedule-toggle"
                  class="btn btn-sm"
                  phx-disable-with="Saving…"
                >{if schedule_active?(@coverage.schedule),
                  do: "Pause recurring scans",
                  else: "Enable recurring scans"}</button>
              </.form>
            </div>
            <p class="text-sm text-base-content/70">
              Incremental hourly, full nightly.
              <.info label="About recurring scans">
                When enabled, incremental scans run hourly at :07 UTC and full refreshes nightly at 02:17 UTC. Enabling queues an initial backfill. Scans stop when the authorizing account loses the required access or the project is archived.
              </.info>
            </p>
            <dl :if={@coverage.schedule} class="grid gap-3 text-sm sm:grid-cols-2">
              <div>
                <dt class="text-base-content/60">Incremental coverage through</dt><dd>
                  {stamp_at(@coverage.schedule.last_incremental_end)}
                </dd>
              </div>
              <div>
                <dt class="text-base-content/60">Last full refresh</dt><dd>
                  {stamp_at(@coverage.schedule.last_refresh_at)}
                </dd>
              </div>
            </dl>
            <p class="text-xs text-base-content/60">
              Latest 10 scans.
              <.info label="About scan completion">
                Use Refresh to update scan status. Completion means the selected retained window was traversed. It does not certify an absence of inefficiency or that unavailable history was inspected.
              </.info>
            </p>
            <p
              :if={@scans_count == 0}
              id="efficiency-scans-empty"
              class="text-sm text-base-content/60"
            >
              No scan history is available for this project.
            </p>
            <div id="efficiency-scans" phx-update="stream" class="space-y-3">
              <article
                :for={{dom_id, scan} <- @streams.scans}
                id={dom_id}
                class="rounded-box border border-base-300 p-3 text-sm"
              >
                <div class="flex justify-between gap-2">
                  <h3 class="font-medium">{state(scan.mode)} scan</h3><span class="badge badge-outline">{scan_state(
                    scan
                  )}</span>
                </div>
                <p class="mt-2">
                  {delimit(scan.pages)} pages · {delimit(scan.requests)} selected requests · {delimit(
                    scan.positions
                  )} selected input positions
                </p>
                <p class="mt-1 text-xs text-base-content/60">
                  Fixed window: {stamp_at(scan.window_start)} to {stamp_at(scan.window_end)}. Requested selection starts {stamp_at(
                    scan.selection_start
                  )}.
                </p>
                <p :if={scan.coverage["read_policy_window_clipped"]} class="mt-2 text-warning">
                  Read policy narrowed the eligible history in this scan.
                </p>
                <p :if={map_size(scan.coverage) > 0} class="mt-1 text-xs text-base-content/60">
                  Last page evidence: {display(scan.coverage["requests_without_derived_identity"])} requests without reconstructed identity; {display(
                    scan.coverage["requests_excluded_transformed"]
                  )} transformed requests excluded; {display(
                    scan.coverage["requests_with_unknown_transport"]
                  )} with unknown transport.
                </p>
                <p :if={scan.coverage["retention_coverage"]} class="mt-1 text-xs text-base-content/60">
                  {scan.coverage["retention_coverage"]}
                </p>
                <p :if={scan.completed_at} class="mt-1 text-xs text-base-content/60">
                  Completed {stamp_at(scan.completed_at)}.
                </p>
                <p :if={scan.last_error} class="mt-2 text-warning">{scan.last_error}</p>
              </article>
            </div>
          </details>
        </section>

        <section
          :if={@live_action == :library and not @loading?}
          id="efficiency-library"
          class="space-y-4"
        >
          <p class="text-sm text-base-content/70">
            Versioned finding definitions.
            <.info label="About the library">
              Versioned definitions describe the claim and its limits. A scan measures each definition marked Pilot detector; the others are definitions only.
            </.info>
          </p>
          <div id="efficiency-definitions" phx-update="stream" class="grid gap-4 lg:grid-cols-2">
            <article
              :for={{dom_id, definition} <- @streams.definitions}
              id={dom_id}
              class="rounded-box border border-base-300 bg-base-100 p-5"
            >
              <div class="flex flex-wrap justify-between gap-2">
                <h2 class="font-semibold">{definition["title"]}</h2><span class="badge badge-outline">{if definition[
                                                                                                            "enabled"
                                                                                                          ],
                                                                                                          do:
                                                                                                            "Pilot detector",
                                                                                                          else:
                                                                                                            "Definition only"}</span>
              </div>
              <p class="mt-2 text-xs text-base-content/60">
                {definition["type_id"]} · v{definition["type_version"]}
              </p>
              <p class="mt-3 text-sm">{definition["claim"]}</p>
              <p class="mt-3 text-sm text-base-content/70">{definition["avoidable_estimate"]}</p>
              <button
                id={"prompt-type-#{definition["type_id"]}"}
                type="button"
                phx-click="preview_prompt"
                phx-value-kind="type"
                phx-value-id={definition["type_id"]}
                class="btn btn-sm mt-3"
              >Preview improvement prompt</button>
              <details class="mt-4 text-sm">
                <summary class="cursor-pointer font-medium">
                  Legitimate cases and verification
                </summary>
                <ul class="mt-2 list-disc space-y-1 pl-5">
                  <li :for={item <- definition["legitimate_cases"]}>{item}</li>
                </ul>
                <p class="mt-3 font-medium">When to abstain</p>
                <ul class="mt-2 list-disc space-y-1 pl-5">
                  <li :for={item <- definition["abstain_when"]}>{item}</li>
                </ul>
                <p class="mt-3 font-medium">Possible experiments</p>
                <ul class="mt-2 list-disc space-y-1 pl-5">
                  <li :for={item <- definition["recommendations"]}>{item}</li>
                </ul>
                <p class="mt-3 font-medium">Evidence limitations</p>
                <ul class="mt-2 list-disc space-y-1 pl-5">
                  <li :for={item <- definition["telemetry_gaps"]}>{item}</li>
                </ul>
                <p class="mt-3">{definition["verification"]}</p>
                <p :if={definition["type_id"] == "ixway.tool_result_replay"} class="mt-3">
                  The default flags at least 16 KiB in ≥4 distinct requests. Analyses record method and configuration revision.
                </p>
                <p :if={definition["type_id"] == "ixway.tool_definition_exposure"} class="mt-3">
                  The default flags definitions ≥4 KiB in ≥4 distinct requests. Provider loading remains unknown.
                </p>
                <p :if={definition["type_id"] == "ixway.retry_streak"} class="mt-3">
                  The default flags ≥3 failures per agent on identical input. Any observed success excludes that operation.
                </p>
              </details>
            </article>
          </div>
        </section>

        <.issue_detail
          :if={not @loading? && @issue_detail}
          detail={@issue_detail}
          review_form={@issue_review_form}
          via={@via}
        />

        <.finding_detail
          :if={not @loading? && @detail}
          detail={@detail}
          evidence={@evidence}
          review_form={@review_form}
          compare_form={@compare_form}
          ctx={%{via: @via, reader: @reader, admitted: @drill_admitted}}
        />
      </div>
    </Layouts.app>
    """
  end
end
