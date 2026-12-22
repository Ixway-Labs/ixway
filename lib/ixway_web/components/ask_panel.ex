defmodule IxwayWeb.AskPanel do
  @moduledoc """
  Ask's question UI — the box, the completed answer, its charts and tables,
  the optional evidence disclosure — as one LiveComponent that `/ask`
  (`IxwayWeb.AskLive`) and the every-page drawer (`IxwayWeb.AskDrawerLive`)
  both render (ADR-0069, ADR-0138, ADR-0141). One implementation, two hosts.

  Each host names a `prefix` every element id is built from — `ask` on the
  page, `ask-drawer` in the drawer — so the two can share a document and
  never an id, and a `mode`: on the page an unready Ask is the full
  prerequisite checklist, in the drawer static gateway setup help and a link to it; both hosts keep the answer full width and put supporting evidence in Ask Details.

  ## The question

  The panel owns one in-flight question at a time: `start_async` runs
  `Ixway.Ask.Loop.run/2` in a task linked to the host, and the loop's
  events — text deltas, each tool call and its result, the running cost —
  come back to this component by `send_update/3`, keyed by the question's
  id so a stale question's tail is dropped. Raw text deltas update activity
  only: they may be tool-phase narration, not an answer. The loop's terminal
  outcome supplies the answer, including any valid partial answer on failure.
  Closing the host ends the task;
  conversation state lives in assigns and nowhere else (transcripts are
  not persisted; the audit row is).

  The answer is rendered by `IxwayWeb.AskAnswer`: bounded Markdown-lite,
  every interpolation escaped, and every UUID an executed query actually
  returned turned into a drill to that entity's page. A UUID the model
  invented is not in the target map and stays plain text — linking one
  would be the citation rule broken in the other direction.

  Every claim cites a query or a doc section: Ask Details lists
  each executed spec with its row count and elapsed time, re-runnable inline
  and openable in the explorer with the spec in the URL, and each
  `read_docs` call badged "doc", with the section it read linked in-app. Tables can only come from a
  `result_id` the loop kept, and so can charts: `IxwayWeb.AskChart` draws a
  `render_chart` binding from that result's rows (ADR-0138). A chart is not
  a query, so the citations list only what ran; a `get_content` read is
  badged and counted, so a reader sees when stored content was sent.

  An `ungrounded` outcome renders the model's words behind a warning that
  says no query ran; a `single_query` answer says ixway wrote it.

  ## Page context (ADR-0141)

  In the drawer the host passes the `location` the asker is on, and the
  panel derives what the model will be told from it through
  `IxwayWeb.AskContext` — on the server, never from what the browser says
  the page shows. The context renders as chips inside Ask Details; each one can
  be left out, and a new location starts a fresh context. The kept context
  goes to the loop as `page_context:`, is listed on the question as
  "Asked from", and the audit row records it.

  ## Configure areas

  A question carries the Configure areas the asker may open, with the Access
  tabs it may open (`IxwayWeb.Configure.readable_pages/1`, read when it
  starts), and `get_settings` returns only settings on those pages. A host that passes
  `toolset: :configure` — the drawer, for a reader whose dashboard is
  Configure alone — gets a question offered the guide and the settings
  tools and no data tool.

  Off until the operator turns it on. The asker's recent questions
  (`Ixway.AskQuestions.recent/2`) are listed under the box so a question
  can be asked again without retyping it; only the question is reused.
  """

  use IxwayWeb, :live_component

  import IxwayWeb.OnboardingComponents, only: [get_started: 1]

  alias Ixway.Ask.{Config, Loop}
  alias Ixway.AskQuestions
  alias Ixway.Query
  alias Ixway.Query.Scope

  alias IxwayWeb.{
    AskAnswer,
    AskChart,
    AskContext,
    AskEvidence,
    DurationText,
    TimeText
  }

  @display_rows 50
  @recent_questions 5

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:location, nil)
     |> assign(:context, %AskContext{})
     |> assign(:asked_with, [])
     |> assign(:question, "")
     |> reset_question()}
  end

  # The loop's events arrive here, by `send_update/3` from the task
  # `start/3` spawned; anything else is the host rendering the panel.
  @impl true
  def update(%{ask_event: {question_id, event}}, socket) do
    cond do
      question_id != socket.assigns.question_id ->
        {:ok, socket}

      Scope.current?(socket.assigns[:question_scope] || socket.assigns.scope) ->
        {:ok, apply_event(socket, event)}

      true ->
        {:ok,
         socket
         |> reset_question()
         |> assign(:scope, Scope.refresh(socket.assigns.scope))
         |> assign(:question_scope, socket.assigns[:question_scope] || socket.assigns.scope)
         |> assign(:context, %AskContext{})
         |> assign(:asked_with, [])
         |> assign(:recent, [])}
    end
  end

  def update(assigns, socket) do
    user = Map.get(assigns, :user)

    {:ok,
     socket
     |> assign(Map.take(assigns, [:id, :dom_id, :prefix, :mode]))
     |> assign(:toolset, Map.get(assigns, :toolset, :full))
     |> assign(:scope, Scope.for_user(user))
     |> assign(:user_id, user && user.id)
     |> initialize()
     |> locate(Map.get(assigns, :location))}
  end

  defp initialize(%{assigns: %{initialized: true}} = socket), do: socket

  defp initialize(socket),
    do: socket |> load_config() |> load_recent() |> assign(:initialized, true)

  # A new location is a new page: derive its context afresh (what the asker
  # removed for the last page does not carry to this one), and re-read the
  # configuration, which may have changed since the drawer last opened.
  defp locate(%{assigns: %{location: location}} = socket, location), do: socket

  defp locate(socket, location) do
    socket
    |> assign(:location, location)
    |> assign(:context, AskContext.derive(location, socket.assigns.scope.caller))
    |> load_config()
  end

  defp load_config(socket) do
    socket
    |> assign(:config, Config.resolve())
    |> assign(:prerequisites, Config.prerequisites())
    |> assign(:consent, Config.consent())
  end

  defp load_recent(%{assigns: %{user_id: nil}} = socket), do: assign(socket, :recent, [])

  defp load_recent(socket) do
    recent =
      if IxwayWeb.AccessPolicy.full_dashboard?(socket.assigns.scope.caller),
        do: AskQuestions.recent(socket.assigns.user_id, @recent_questions),
        else: []

    assign(socket, :recent, recent)
  end

  defp reset_question(socket) do
    socket
    |> assign(:configuration_changed?, false)
    |> assign(:activity, "Thinking")
    |> assign(:status, :idle)
    |> assign(:question_id, nil)
    |> assign(:asked_at, nil)
    |> assign(:answer, "")
    |> assign(:tool_calls, [])
    |> assign(:results, %{})
    |> assign(:link_admitted, MapSet.new())
    |> assign(:cost, %{usd: nil, unpriced: false, input_tokens: nil, output_tokens: nil})
    |> assign(:outcome, nil)
    |> assign(:outcome_reason, nil)
    |> assign(:error, nil)
    |> assign(:page_context, nil)
  end

  ## Events

  defp authorized_handle_event("ask", %{"question" => question}, socket) do
    question = String.trim(question)

    reviewed = reviewed_connection(socket)
    socket = load_config(socket)

    case {socket.assigns.config, socket.assigns.status} do
      {{:ok, config}, status} when question != "" and status != :running ->
        if reviewed == reviewed_connection(socket) do
          {:noreply, start(socket, question, config)}
        else
          {:noreply, assign(socket, question: question, configuration_changed?: true)}
        end

      _otherwise ->
        {:noreply, socket}
    end
  end

  defp authorized_handle_event("cancel", _params, socket) do
    socket = cancel_async(socket, :ask)

    if socket.assigns.status == :running do
      record(socket, "cancelled", nil)
      {:noreply, socket |> assign(:status, :done) |> assign(:outcome, "cancelled")}
    else
      {:noreply, socket}
    end
  end

  defp authorized_handle_event("reuse", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.recent, &(&1.id == id)) do
      nil -> {:noreply, socket}
      row -> {:noreply, assign(socket, :question, row.question)}
    end
  end

  defp authorized_handle_event("rerun", %{"index" => index}, socket) do
    index = String.to_integer(index)

    case Enum.find(socket.assigns.tool_calls, &(&1.index == index and is_map(&1.spec))) do
      nil ->
        {:noreply, socket}

      call ->
        {:noreply, rerun(socket, call)}
    end
  end

  defp authorized_handle_event("drop_context", %{"key" => key}, socket),
    do: {:noreply, update(socket, :context, &AskContext.drop(&1, key))}

  # An already-mounted drawer can send the retired action across a rolling upgrade.
  defp authorized_handle_event("mint_ask_key", _params, socket), do: {:noreply, socket}

  defp reviewed_connection(%{assigns: %{config: {:ok, config}, consent: consent}}),
    do: {config.model, config.backend_id, config.limits, consent}

  defp reviewed_connection(_socket), do: nil

  defp start(socket, question, config) do
    question_id = Ecto.UUID.generate()
    parent = self()
    id = socket.assigns.id
    scope = socket.assigns.scope
    user_id = socket.assigns.user_id
    page_context = AskContext.payload(socket.assigns.context)
    provider_opts = Application.get_env(:ixway, Ixway.Ask, []) |> Keyword.take([:provider])
    # Areas, plus the Access tabs it may open (`IxwayWeb.Configure.readable_pages/1`).
    areas = IxwayWeb.Configure.readable_pages(scope.caller)

    # The drawer's data tools are an org-wide reader's, decided again when
    # each question starts rather than when the drawer mounted.
    toolset =
      if socket.assigns.mode == :drawer and
           not IxwayWeb.AccessPolicy.full_dashboard?(scope.caller),
         do: :configure,
         else: socket.assigns.toolset

    socket
    |> reset_question()
    |> assign(:question, question)
    |> assign(:question_id, question_id)
    |> assign(:question_scope, Scope.refresh(scope))
    |> assign(:asked_at, DateTime.utc_now())
    |> assign(:usage_started_at, System.monotonic_time(:millisecond))
    |> assign(:asked_with, AskContext.items(socket.assigns.context))
    |> assign(:page_context, page_context)
    |> assign(:status, :running)
    |> start_async(:ask, fn ->
      Loop.run(
        question,
        provider_opts ++
          [
            question_id: question_id,
            scope: scope,
            user_id: user_id,
            config: config,
            page_context: page_context,
            toolset: toolset,
            configure_areas: areas,
            emit: &send_update(parent, __MODULE__, id: id, ask_event: {question_id, &1})
          ]
      )
    end)
  end

  defp rerun(socket, call) do
    case Query.run(call.spec, socket.assigns.scope) do
      {:ok, result} ->
        updated = %{
          call
          | result_id: result.result_id,
            row_count: result.row_count,
            elapsed_ms: result.elapsed_ms,
            ok: true,
            error: nil
        }

        socket
        |> assign(
          :tool_calls,
          Enum.map(socket.assigns.tool_calls, &if(&1.index == call.index, do: updated, else: &1))
        )
        |> assign(:results, Map.put(socket.assigns.results, result.result_id, result))
        |> assign_link_admitted()

      {:error, reason} ->
        message = "Re-run failed: #{query_error(reason)}"
        updated = %{call | ok: false, error: message}

        assign(
          socket,
          :tool_calls,
          Enum.map(socket.assigns.tool_calls, &if(&1.index == call.index, do: updated, else: &1))
        )
    end
  end

  ## The loop's events

  # A provider can emit prose and then request another tool in the same turn.
  # Only the loop's terminal outcome identifies the answer (or a valid partial
  # answer). Raw deltas therefore signal progress without becoming answer text.
  defp apply_event(socket, {:text_delta, _text}),
    do: assign(socket, :activity, "Preparing response")

  defp apply_event(socket, {:tool_call, %{index: index, name: name, args: args}}) do
    call = %{
      index: index,
      name: name,
      args: args,
      ok: nil,
      row_count: nil,
      elapsed_ms: nil,
      result_id: nil,
      spec: nil,
      error: nil,
      chart: nil,
      coverage: nil,
      queries: [],
      keys: nil
    }

    update(socket, :tool_calls, &(&1 ++ [call]))
  end

  defp apply_event(socket, {:tool_result, meta}) do
    socket
    |> assign(:activity, "Preparing answer")
    |> update(:tool_calls, fn calls ->
      Enum.map(
        calls,
        &if(&1.index == meta.index,
          do:
            Map.merge(
              &1,
              Map.take(meta, [
                :ok,
                :row_count,
                :elapsed_ms,
                :result_id,
                :spec,
                :error,
                :chart,
                :coverage,
                :queries,
                :keys
              ])
            ),
          else: &1
        )
      )
    end)
    |> assign_link_admitted()
  end

  defp apply_event(socket, {:turn, %{cost: cost}}),
    do: update(socket, :cost, &Map.merge(&1, cost))

  # The fallback now prepares a constrained query instead of a model answer.
  # Raw tool-phase prose has not been published; retain an empty answer until
  # the loop returns the validated query's authoritative outcome.
  defp apply_event(socket, {:phase, :single_query}),
    do: socket |> assign(:answer, "") |> assign(:activity, "Preparing a query")

  defp apply_event(socket, {:stopped, _reason}), do: socket

  # The sessions, requests and outputs an answer names, narrowed to those whose
  # page admits the asker (`AccessPolicy.admitted_details/2`). Read when a tool
  # result lands, not on every render.
  defp assign_link_admitted(%{assigns: assigns} = socket) do
    refs = AskAnswer.refs(assigns.tool_calls, assigns.results)

    assign(
      socket,
      :link_admitted,
      if(refs == [],
        do: MapSet.new(),
        else: IxwayWeb.AccessPolicy.admitted_details(assigns.scope.caller, refs)
      )
    )
  end

  defp authorized_handle_async(:ask, _result, %{assigns: %{status: :done}} = socket),
    do: {:noreply, socket}

  defp authorized_handle_async(:ask, {:ok, outcome}, socket) do
    usage_outcome(socket, if(outcome.outcome == "answered", do: "success", else: "failed"))

    {:noreply,
     socket
     |> load_recent()
     |> assign(:status, :done)
     |> assign(:answer, outcome.answer)
     |> assign(:tool_calls, outcome.tool_calls)
     |> assign(:results, outcome.results)
     |> assign_link_admitted()
     |> assign(:cost, outcome.cost)
     |> assign(:outcome, outcome.outcome)
     |> assign(:outcome_reason, outcome.stop_reason)
     |> assign(:error, outcome.error)}
  end

  defp authorized_handle_async(:ask, {:exit, reason}, socket) do
    usage_outcome(socket, "failed")
    record(socket, "error", inspect(reason))

    {:noreply,
     socket
     |> load_recent()
     |> assign(:status, :done)
     |> assign(:outcome, "error")
     |> assign(:error, reason)}
  end

  # The loop writes its own row when it returns; a task that died or was
  # cancelled did not get there, so the page writes the row for it.
  defp record(socket, outcome, error) do
    if outcome == "cancelled", do: usage_outcome(socket, "cancelled")

    {:ok, _row} =
      AskQuestions.record(%{
        id: socket.assigns.question_id,
        user_id: socket.assigns.user_id,
        asked_at: socket.assigns.asked_at,
        question: socket.assigns.question,
        model_id: with({:ok, config} <- socket.assigns.config, do: config.model),
        backend_id: with({:ok, config} <- socket.assigns.config, do: config.backend_id),
        iterations: 0,
        tool_calls:
          %{
            "mode" => with({:ok, config} <- socket.assigns.config, do: to_string(config.mode)),
            "calls" => Enum.map(socket.assigns.tool_calls, &stringify/1)
          }
          |> then(
            &if(socket.assigns.page_context,
              do: Map.put(&1, "page_context", socket.assigns.page_context),
              else: &1
            )
          ),
        answer_text: socket.assigns.answer,
        outcome: outcome,
        stop_reason: error,
        cost_usd: socket.assigns.cost.usd,
        unpriced: socket.assigns.cost.unpriced
      })

    :ok
  end

  defp stringify(call), do: Map.new(call, fn {key, value} -> {Atom.to_string(key), value} end)

  defp usage_outcome(socket, outcome) do
    duration = max(System.monotonic_time(:millisecond) - socket.assigns.usage_started_at, 0)
    Ixway.PlatformAnalytics.record(socket.assigns.scope.caller, "ask_question", outcome, duration)
  end

  ## Render

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:display_rows, @display_rows)
      |> assign(
        :can_setup_gateway,
        match?({:off, _}, assigns.config) and assigns.mode == :drawer and
          IxwayWeb.AccessPolicy.full_dashboard?(assigns.scope.caller)
      )
      |> assign(
        :can_setup_intelligence,
        match?({:off, _}, assigns.config) and
          IxwayWeb.AccessPolicy.configure_area?("intelligence", assigns.scope.caller)
      )
      |> assign(
        :single_query,
        single_query_call(assigns.outcome, assigns.outcome_reason, assigns.tool_calls)
      )
      |> assign(
        :targets,
        AskAnswer.targets(assigns.tool_calls, assigns.results, %{
          reader: IxwayWeb.AccessPolicy.link_admission(assigns.scope.caller),
          admitted: assigns.link_admitted
        })
      )
      |> assign(:items, AskContext.items(assigns.context))
      |> assign(
        :ceiling,
        case assigns.config do
          {:ok, config} -> config.limits.max_cost_usd
          _unavailable -> nil
        end
      )

    ~H"""
    <div id={assigns[:dom_id] || @id} class="flex flex-col gap-4">
      <%= case {@config, @mode} do %>
        <% {{:off, reason}, :drawer} -> %>
          <section
            id={"#{@prefix}-disabled"}
            class="rounded-box border border-base-300 bg-base-100 p-4 text-sm"
          >
            <p class="font-medium">Ask is not set up yet.</p>
            <p :if={reason == :query_disabled} class="text-base-content/70">
              Data Explorer and the query API are off. Ask needs them to answer a question.
            </p>
            <p :if={reason != :query_disabled} class="text-base-content/70">
              Check the Ask settings for its model, internal key and data access.
            </p>
            <p :if={@can_setup_gateway} class="mt-2 text-base-content/70">
              The setup steps below work before Ask can answer and send nothing to a model.
            </p>
            <p :if={!@can_setup_gateway} class="mt-2 text-base-content/70">
              Ask is configured by an instance owner or operator.
            </p>
            <.link
              :if={@can_setup_intelligence}
              id={"#{@prefix}-setup"}
              navigate={
                if reason == :query_disabled,
                  do: prerequisite_target(:query).href,
                  else: IxwayWeb.Configure.tab_path("intelligence", "ask")
              }
              class="btn btn-primary btn-xs mt-2"
            >
              {if reason == :query_disabled, do: "Open query settings", else: "Set up Ask"}
            </.link>
          </section>
          <.get_started
            :if={@can_setup_gateway}
            id={"#{@prefix}-onboarding"}
            title="Set up this gateway"
            compact
            connect_open?={IxwayWeb.AccessPolicy.discoverable?(IxwayWeb.HarnessLive, @scope.caller)}
          />
        <% {{:off, _reason}, :page} -> %>
          <section
            id={"#{@prefix}-disabled"}
            aria-labelledby={"#{@prefix}-checklist-title"}
            class="rounded-box border border-base-300 bg-base-100 p-4"
          >
            <h2 id={"#{@prefix}-checklist-title"} class="font-semibold">
              {checklist_title(@prerequisites)}
            </h2>
            <p class="text-sm text-base-content/70">
              Everything Ask needs, in the order to set it up.
              <.link
                :if={@can_setup_intelligence}
                navigate={IxwayWeb.Configure.tab_path("intelligence", "ask")}
                class="link"
              >Open Ask settings</.link>
            </p>
            <ol id={"#{@prefix}-checklist"} class="mt-3 space-y-2">
              <li
                :for={item <- @prerequisites}
                id={"#{@prefix}-prereq-#{item.id}"}
                data-met={to_string(item.met?)}
                class="flex flex-wrap items-start gap-3 rounded-box border border-base-300 p-3"
              >
                <.icon
                  name={if(item.met?, do: "hero-check-circle", else: "hero-minus-circle")}
                  class={[
                    "mt-0.5 size-5 shrink-0",
                    if(item.met?, do: "text-success", else: "text-base-content/40")
                  ]}
                />
                <div class="min-w-0 flex-1">
                  <p class="text-sm font-medium">{prerequisite_title(item)}</p>
                  <p class="text-xs text-base-content/65">{prerequisite_detail(item)}</p>
                </div>
                <.prerequisite_action :if={@can_setup_intelligence} item={item} prefix={@prefix} />
              </li>
            </ol>
            <details id={"#{@prefix}-consent"} class="mt-3 text-xs text-base-content/70">
              <summary class="cursor-pointer">What Ask sends, and where</summary>
              <p class="mt-1">{@consent}</p>
            </details>
          </section>
        <% {{:ok, _config}, _mode} -> %>
          <form
            id={"#{@prefix}-form"}
            phx-submit="ask"
            phx-target={@myself}
            class="flex flex-col gap-2"
          >
            <p :if={@configuration_changed?} id={"#{@prefix}-configuration-changed"} role="status">
              Ask’s settings changed. Review the current disclosure and submit your question again. {@consent}
            </p>
            <textarea
              id={"#{@prefix}-question"}
              phx-hook="SubmitShortcut"
              name="question"
              rows="3"
              class="textarea ix-textarea w-full"
              placeholder={placeholder(@toolset)}
              disabled={@status == :running}
            >{@question}</textarea>
            <div class="flex items-center gap-2">
              <button
                id={"#{@prefix}-submit"}
                type="submit"
                class="btn btn-primary btn-sm"
                disabled={@status == :running}
              >
                <span :if={@status == :running} class="loading loading-spinner loading-xs"></span> Ask
              </button>
              <button
                :if={@status == :running}
                id={"#{@prefix}-cancel"}
                type="button"
                class="btn btn-ghost btn-sm"
                phx-click="cancel"
                phx-target={@myself}
              >
                Cancel
              </button>
              <span
                id={"#{@prefix}-status"}
                role="status"
                aria-live="polite"
                aria-atomic="true"
                class="text-sm text-muted"
              >{activity_label(@status, @outcome, @activity, @tool_calls)}</span>
              <span
                :if={@status != :running}
                id={"#{@prefix}-shortcut"}
                class="ml-auto text-xs text-base-content/60"
              >
                ⌘↵ or Ctrl↵ to send
              </span>
            </div>
          </form>

          <div :if={@recent != []} id={"#{@prefix}-recent"} class="text-xs">
            <p class="font-medium text-base-content/70">Your recent questions</p>
            <ul class="mt-1 space-y-1">
              <li
                :for={row <- @recent}
                id={"#{@prefix}-recent-#{row.id}"}
                class="flex min-w-0 items-center gap-2"
              >
                <button
                  type="button"
                  phx-click="reuse"
                  phx-target={@myself}
                  phx-value-id={row.id}
                  disabled={@status == :running}
                  class="btn btn-ghost btn-xs min-w-0 flex-1 justify-start truncate font-normal"
                  title="Put this question back in the box"
                >
                  <span class="truncate">{row.question}</span>
                </button>
                <span class="shrink-0 text-base-content/60">
                  {humanize_outcome(row.outcome)} · {TimeText.display(row.asked_at, :short)}
                </span>
              </li>
            </ul>
          </div>
      <% end %>

      <section
        :if={@status != :idle}
        class="flex min-w-0 flex-col gap-4"
      >
        <div class="flex min-w-0 flex-col gap-4">
          <div class="card bg-base-100 shadow-sm">
            <div class="card-body">
              <h2 class="card-title text-base">Answer</h2>
              <div
                :if={@outcome == "ungrounded"}
                id={"#{@prefix}-ungrounded"}
                class="alert alert-warning"
              >
                <.icon name="hero-exclamation-triangle" class="size-5" />
                <div>
                  <p class="font-medium">
                    {ungrounded_headline(@tool_calls)} Nothing below is cited, and any numbers in it cannot be trusted.
                  </p>
                  <p class="text-xs">
                    The model answered without using the tools it was given{emulated_note(
                      @outcome_reason
                    )}. Prefer a model and backend that emit native tool calls; the text is shown as it arrived.
                  </p>
                </div>
              </div>
              <div
                :if={@single_query}
                id={"#{@prefix}-single-query"}
                class="alert alert-info alert-soft flex-col items-start gap-1 text-left"
              >
                <p class="text-sm font-medium">
                  Answered by a single query.
                </p>
                <p class="text-xs">
                  ixway ran one validated query under your scope and prepared this answer.
                </p>
              </div>
              <AskAnswer.answer
                id={"#{@prefix}-answer"}
                text={@answer}
                targets={@targets}
                class="max-w-none overflow-x-auto"
              />
              <p
                :if={@outcome && @outcome not in ["answered", "ungrounded"]}
                id={"#{@prefix}-outcome"}
                class="text-xs text-warning"
              >
                {outcome_text(@outcome, @error)}
              </p>
            </div>
          </div>
        </div>
      </section>

      <details
        :if={match?({:ok, _}, @config)}
        id={"#{@prefix}-details-#{@question_id || "context"}"}
        data-ask-details
        class="rounded-box border border-base-300 bg-base-100"
      >
        <summary class="cursor-pointer px-4 py-3 font-medium">Ask Details</summary>
        <div class="flex min-w-0 flex-col gap-4 p-4">
          <div :if={@mode == :drawer} id={"#{@prefix}-context"} class="flex flex-col gap-1 text-xs">
            <%= if @items == [] do %>
              <p class="text-base-content/65">
                No page context: the question goes on its own.
              </p>
            <% else %>
              <p class="text-base-content/70">Your question will say where you are:</p>
              <ul class="flex flex-wrap gap-1.5" aria-label="Page context">
                <li
                  :for={item <- @items}
                  id={"#{@prefix}-context-#{item.key}"}
                  class="badge badge-soft badge-primary h-auto max-w-full gap-1 py-0.5"
                >
                  <span class="truncate">{item.label}</span>
                  <button
                    type="button"
                    phx-click="drop_context"
                    phx-value-key={item.key}
                    phx-target={@myself}
                    aria-label={"Leave out " <> item.label}
                    class="cursor-pointer hover:text-error"
                  >
                    ✕
                  </button>
                </li>
              </ul>
            <% end %>
            <p
              :if={@context.ignored != []}
              id={"#{@prefix}-context-ignored"}
              class="text-base-content/60"
            >
              Not read from the address: {Enum.map_join(@context.ignored, ", ", & &1.param)}.
            </p>
          </div>

          <div id={"#{@prefix}-consent"} class="text-xs text-muted">
            <h3 class="font-medium">Scope and disclosure</h3><p>{@consent}</p>
            <p id={"#{@prefix}-limits"}>
              Each question can spend up to <span id={"#{@prefix}-ceiling"}><.money amount={@ceiling} /></span>, within the Ask key’s own budget.
            </p>
            <p :if={@asked_with != []} id={"#{@prefix}-asked-with"}>
              Asked from: {Enum.map_join(@asked_with, " · ", & &1.label)}
            </p>
            <p :if={content_reads(@tool_calls) > 0} id={"#{@prefix}-content-reads"}>
              Stored content read {content_reads(@tool_calls)} {if content_reads(@tool_calls) == 1,
                do: "time",
                else: "times"}.
            </p>
          </div>
          <div :if={@single_query} id={"#{@prefix}-single-query-details"} class="min-w-0">
            <details class="w-full min-w-0">
              <summary class="cursor-pointer text-xs">spec</summary>
              <pre
                id={"#{@prefix}-single-query-spec"}
                class="mt-1 max-h-48 min-w-0 overflow-x-auto overflow-y-auto rounded bg-base-200 p-2 font-mono text-xs"
              ><%= Jason.encode!(@single_query.spec, pretty: true) %></pre>
            </details>
            <div class="flex gap-2">
              <button
                id={"#{@prefix}-single-query-rerun"}
                type="button"
                class="btn btn-ghost btn-xs"
                phx-click="rerun"
                phx-target={@myself}
                phx-value-index={@single_query.index}
                disabled={@status == :running}
              >
                Re-run
              </button>
              <.link
                id={"#{@prefix}-single-query-open"}
                navigate={~p"/explore?#{[spec: Jason.encode!(@single_query.spec)]}"}
                class="btn btn-ghost btn-xs"
              >
                Open in explorer
              </.link>
            </div>
          </div>
          <div
            :for={call <- @tool_calls}
            :if={chart = drawable(call, @results)}
            id={"#{@prefix}-chart-#{call.index}"}
            class="card bg-base-100 shadow-sm"
          >
            <div class="card-body gap-2">
              <h3 class="text-sm font-medium">{chart.title || chart_heading(chart)}</h3>
              <div class="min-w-0 overflow-x-auto">
                <AskChart.chart
                  id={"#{@prefix}-chart-#{call.index}-plot"}
                  chart={chart}
                  result={@results[chart.result_id]}
                  targets={@targets}
                />
              </div>
              <div class="flex flex-wrap items-center gap-2 text-xs text-base-content/60">
                <span>
                  Drawn from Result {result_index(@tool_calls, chart.result_id)}. The title is the model's; every number is the query's.
                </span>
                <.link
                  id={"#{@prefix}-chart-#{call.index}-open"}
                  navigate={~p"/explore?#{[spec: Jason.encode!(chart.spec)]}"}
                  class="btn btn-ghost btn-xs"
                >
                  Open in explorer
                </.link>
              </div>
            </div>
          </div>

          <div
            :for={call <- result_calls(@tool_calls, @results)}
            :if={result = @results[call.result_id]}
            class="card bg-base-100 shadow-sm"
          >
            <div class="card-body">
              <h3 class="text-sm font-medium">
                Result {call.index}
                <span class="badge badge-ghost badge-xs">
                  {result.row_count} rows · {took(result.elapsed_ms)}
                </span>
                <span :if={result.truncated} class="badge badge-warning badge-xs">truncated</span>
              </h3>
              <AskEvidence.coverage id={"#{@prefix}-result-#{call.index}-coverage"} result={result} />
              <AskEvidence.records
                id={"#{@prefix}-result-#{call.index}-records"}
                result={result}
                targets={@targets}
              />
              <details class="min-w-0">
                <summary class="cursor-pointer text-xs font-medium">Inspect returned rows</summary>
                <div id={"#{@prefix}-result-#{call.index}-scroll"} class="min-w-0 overflow-x-auto">
                  <AskAnswer.result_table
                    id={"#{@prefix}-result-#{call.index}"}
                    columns={IxwayWeb.QueryColumns.display(result)}
                    rows={Enum.take(result.rows, @display_rows)}
                    targets={@targets}
                  />
                </div>
                <p :if={result.row_count > @display_rows} class="text-xs text-base-content/60">
                  Showing the first {@display_rows} of {result.row_count} rows.
                </p>
              </details>
            </div>
          </div>
          <div class="card bg-base-100 shadow-sm">
            <div class="card-body gap-2">
              <h2 class="card-title text-base">Evidence and sources</h2>
              <p
                :if={@tool_calls == [] and @outcome != "ungrounded"}
                class="text-xs text-base-content/60"
              >
                None yet.
              </p>
              <p
                :if={@outcome == "ungrounded"}
                id={"#{@prefix}-citations-none"}
                class="text-xs text-warning"
              >
                {ungrounded_headline(@tool_calls)}
              </p>
              <ol id={"#{@prefix}-citations"} class="ix-cites">
                <li
                  :for={call <- citations(@tool_calls)}
                  id={"#{@prefix}-query-#{call.index}"}
                  class="min-w-0 border-t border-base-300 p-2 text-xs first:border-t-0"
                >
                  <div class="flex items-center gap-1">
                    <span class="font-mono">{call.name}</span>
                    <span :if={call.ok == nil} class="loading loading-dots loading-xs"></span>
                    <span
                      :if={call.ok == true and call.name == "get_content"}
                      class="badge badge-warning badge-xs"
                      title="Stored content was read and sent to the model (ask.include_content)"
                    >
                      {call.row_count} {if call.row_count == 1, do: "block", else: "blocks"} read
                    </span>
                    <span
                      :if={call.name == "read_docs"}
                      class="badge badge-info badge-xs"
                      title="A configuration guide read: behaviour and defaults, not this installation's values"
                    >
                      doc
                    </span>
                    <span
                      :if={call.ok == true and call.name == "get_settings"}
                      class="badge badge-info badge-xs"
                      title="This installation's current values, from the areas you may open"
                    >
                      {call.row_count} {if call.row_count == 1, do: "setting", else: "settings"}
                    </span>
                    <.link
                      :if={call.ok == true and call.name == "setup_status"}
                      navigate={~p"/configure/setup"}
                      class="link"
                    >Setup checklist</.link>
                    <span
                      :if={call.ok == true and call.name == "get_routing_policy"}
                      class="badge badge-info badge-xs"
                    >
                      policy
                    </span>
                    <span
                      :if={
                        call.ok == true and
                          call.name not in ~w(get_content read_docs get_settings get_routing_policy setup_status)
                      }
                      class="badge badge-success badge-xs"
                    >
                      {call.row_count} rows<span :if={call.elapsed_ms}> · {took(call.elapsed_ms)}</span>
                    </span>
                    <span
                      :if={call.ok == false}
                      class="badge badge-error badge-xs"
                      title={call.error}
                    >failed</span>
                  </div>
                  <p :if={call.ok == false} class="mt-1 text-error">{call.error}</p>
                  <.doc_read :if={call.name == "read_docs" and call.ok == true} call={call} />
                  <AskEvidence.summary
                    :if={Map.get(call, :coverage)}
                    id={"#{@prefix}-query-#{call.index}-coverage"}
                    coverage={call.coverage}
                  />
                  <details :if={Map.get(call, :queries, []) != []} class="mt-1 min-w-0">
                    <summary class="cursor-pointer">
                      Contributing queries ({length(call.queries)})
                    </summary>
                    <div :for={query <- call.queries} class="mt-2 min-w-0">
                      <.link
                        navigate={~p"/explore?#{[spec: Jason.encode!(query)]}"}
                        class="link link-primary"
                      >Open contributing query in explorer</.link>
                      <pre class="mt-1 max-h-48 overflow-auto rounded bg-base-200 p-2 font-mono text-xs">{Jason.encode!(query, pretty: true)}</pre>
                    </div>
                  </details>
                  <details :if={is_map(call.spec)} class="mt-1 min-w-0">
                    <summary class="cursor-pointer">spec</summary>
                    <pre
                      id={"#{@prefix}-query-#{call.index}-spec"}
                      class="mt-1 max-h-48 min-w-0 overflow-x-auto overflow-y-auto rounded bg-base-200 p-2 font-mono text-xs"
                    ><%= Jason.encode!(call.spec, pretty: true) %></pre>
                  </details>
                  <div :if={is_map(call.spec)} class="mt-1 flex gap-2">
                    <button
                      :if={call.name != "get_content"}
                      id={"#{@prefix}-query-#{call.index}-rerun"}
                      type="button"
                      class="btn btn-ghost btn-xs"
                      phx-click="rerun"
                      phx-target={@myself}
                      phx-value-index={call.index}
                      disabled={@status == :running}
                    >
                      Re-run
                    </button>
                    <.link
                      id={"#{@prefix}-query-#{call.index}-open"}
                      navigate={~p"/explore?#{[spec: Jason.encode!(call.spec)]}"}
                      class="btn btn-ghost btn-xs"
                    >
                      Open in explorer
                    </.link>
                  </div>
                </li>
              </ol>
            </div>
          </div>
        </div>
      </details>
    </div>
    """
  end

  attr :call, :map, required: true

  # What a docs read was: the section it returned, linked in-app, or the
  # words it searched for and how many sections matched.
  defp doc_read(%{call: %{args: %{"section" => id}}} = assigns) do
    assigns = assign(assigns, :section, Ixway.Docs.section(id))

    ~H"""
    <p :if={@section} class="mt-1 flex min-w-0 flex-wrap items-baseline gap-x-2">
      <.link href={Ixway.Docs.url(@section)} target="_blank" class="link link-primary">{@section.title}</.link>
      <span class="min-w-0 break-all font-mono text-base-content/60">{@section.id}</span>
    </p>
    """
  end

  defp doc_read(%{call: %{args: %{"query" => query}}} = assigns) do
    assigns = assign(assigns, :query, query)

    ~H"""
    <p class="mt-1 text-base-content/70">
      Searched “{@query}” · {@call.row_count} {if @call.row_count == 1,
        do: "section",
        else: "sections"}
    </p>
    """
  end

  # The executed spec of a single-query answer, or nil for every other
  # outcome: the note only stands where ixway itself wrote the answer.
  defp single_query_call("answered", "single_query", tool_calls),
    do: Enum.find(tool_calls, &(&1.name == "single_query" and &1.ok == true and is_map(&1.spec)))

  defp single_query_call(_outcome, _reason, _tool_calls), do: nil

  # A chart the loop accepted, whose result this page still holds. A
  # binding whose result is gone draws nothing rather than a guess.
  defp drawable(%{name: "render_chart", ok: true} = call, results) do
    case Map.get(call, :chart) do
      %{result_id: id} = chart -> if Map.has_key?(results, id), do: chart
      _none -> nil
    end
  end

  defp drawable(_call, _results), do: nil

  defp chart_heading(%{type: "table", x: x, y: y}), do: "#{x} and #{y}"
  defp chart_heading(%{y: y, x: x}), do: "#{y} by #{x}"

  defp result_calls(tool_calls, results) do
    calls = Enum.filter(tool_calls, &Map.has_key?(results, &1.result_id))

    if Enum.any?(tool_calls, &(&1.name == "get_work_summary" and &1.ok == true)) do
      known = MapSet.new(calls, & &1.result_id)

      extra =
        results
        |> Enum.reject(fn {id, _} -> MapSet.member?(known, id) end)
        |> Enum.sort_by(fn {id, result} -> {to_string(result.entity), id} end)
        |> Enum.with_index(1)
        |> Enum.map(fn {{id, result}, index} ->
          %{index: "work-#{result.entity}-#{index}", result_id: id}
        end)

      calls ++ extra
    else
      calls
    end
  end

  defp result_index(tool_calls, result_id) do
    case Enum.find(tool_calls, &(&1.result_id == result_id)) do
      %{index: index} -> index
      nil -> String.slice(result_id, 0, 8)
    end
  end

  # Evidence lists data reads and failed tool diagnostics. A successful
  # chart cites a retained result; a failed chart remains inspectable.
  defp citations(tool_calls),
    do: Enum.reject(tool_calls, &(&1.name == "render_chart" and &1.ok != false))

  defp content_reads(tool_calls),
    do: Enum.count(tool_calls, &(&1.name == "get_content" and &1.ok == true))

  # "no queries ran" is the honest line for the shape that was observed; a
  # model that ran one query and then wrote a second as JSON gets the other.
  defp ungrounded_headline(tool_calls) do
    if Enum.any?(
         tool_calls,
         &(&1.ok == true and
             &1.name in ~w(run_query get_session get_work_summary get_settings get_routing_policy setup_status))
       ),
       do: "This answer went beyond the queries that ran.",
       else: "No queries ran."
  end

  defp placeholder(:configure), do: "What does this setting do, and what is it set to?"
  defp placeholder(_toolset), do: "Where did spend go this week, and what did it produce?"

  defp emulated_note("emulated_tool_call"), do: " — it wrote one out as JSON text instead"
  defp emulated_note(_reason), do: ""

  defp activity_label(:idle, _outcome, _activity, _calls), do: "Ready"
  defp activity_label(:done, outcome, _activity, _calls), do: humanize_outcome(outcome || "done")

  defp activity_label(:running, _outcome, activity, calls) do
    case Enum.find(Enum.reverse(calls), &is_nil(&1.ok)) do
      nil -> activity
      call -> tool_activity(call.name)
    end
  end

  defp tool_activity(name) when name in ~w(run_query single_query), do: "Querying data"
  defp tool_activity("read_docs"), do: "Reading documentation"
  defp tool_activity("get_content"), do: "Reading permitted content"
  defp tool_activity("setup_status"), do: "Checking setup readiness"
  defp tool_activity("get_settings"), do: "Reading current settings"
  defp tool_activity("get_routing_policy"), do: "Reading routing policy"

  defp tool_activity(name) when name in ~w(get_session get_work_summary),
    do: "Reading matching records"

  defp tool_activity("describe_schema"), do: "Reading available fields"
  defp tool_activity("render_chart"), do: "Preparing results"
  defp tool_activity(_name), do: "Using a tool"

  defp took(ms), do: DurationText.format(ms)

  defp humanize_outcome(nil), do: "—"
  defp humanize_outcome(outcome), do: String.replace(outcome, "_", " ")

  defp outcome_text("ungrounded", _error),
    do: "No query ran behind this text; it is not an answer this page will cite."

  defp outcome_text("budget_exceeded", _error),
    do: "Stopped at the cost ceiling for this question."

  defp outcome_text("tool_call_limit", _error),
    do:
      "Reached the limit on queries per question; the model was asked to answer with what it had."

  defp outcome_text("iteration_limit", _error),
    do: "Reached the limit on steps for this question."

  defp outcome_text("max_tokens", _error),
    do: "The model reached its output limit before completing the answer."

  defp outcome_text("refused", _error), do: "The model refused to answer."
  defp outcome_text("cancelled", _error), do: "Cancelled."

  defp outcome_text("backend_error", error),
    do:
      "The configured model is unavailable (#{describe_error(error)}); the answer is whatever arrived."

  defp outcome_text(_other, error), do: "The question failed: #{describe_error(error)}"

  # A failure in the reader's words; crash categories are also retained in
  # the audit row. Never render the stack trace or arbitrary provider payload.
  defp describe_error({:provider_crashed, {reason, _stack}}) when is_atom(reason),
    do: "the model client crashed (#{reason})"

  defp describe_error({:provider_crashed, _reason}), do: "the model client crashed"

  defp describe_error({:status, status, _body, _id}), do: "the backend answered HTTP #{status}"
  defp describe_error({:transport, :timeout}), do: "the connection timed out"
  defp describe_error({:transport, :econnrefused}), do: "the connection was refused"
  defp describe_error({:transport, _reason}), do: "the connection failed"

  defp describe_error(%{"type" => type}) when is_binary(type),
    do: String.replace(type, "_", " ")

  defp describe_error(%{__exception__: true} = exception),
    do: exception |> Exception.message() |> String.slice(0, 200)

  defp describe_error(message) when is_binary(message), do: String.slice(message, 0, 200)
  defp describe_error(_other), do: "an unexpected error"

  defp query_error({:invalid, problems}) when is_list(problems),
    do: "the query is no longer valid (" <> Enum.map_join(problems, "; ", &problem_text/1) <> ")."

  defp query_error(:busy), do: "the query service is busy. Try again in a moment."
  defp query_error(:timeout), do: "the query took too long."
  defp query_error(:disabled), do: "queries are turned off on this gateway."
  defp query_error(_other), do: "the query could not run."

  defp problem_text(%{path: path, message: message}), do: "#{path}: #{message}"
  defp problem_text(_problem), do: "invalid"

  ## The prerequisite checklist

  defp checklist_title(prerequisites) do
    case Enum.count(prerequisites, &(not &1.met?)) do
      0 -> "Ask is almost ready. Reload the page."
      1 -> "Ask needs one more step"
      count -> "Ask needs #{count} more steps"
    end
  end

  defp prerequisite_title(%{id: :enabled, met?: true}), do: "Ask is turned on"
  defp prerequisite_title(%{id: :enabled}), do: "Turn Ask on"
  defp prerequisite_title(%{id: :query, met?: true}), do: "Data queries are enabled"
  defp prerequisite_title(%{id: :query}), do: "Enable Data Explorer and the query API"
  defp prerequisite_title(%{id: :model, met?: true}), do: "A model answers questions"
  defp prerequisite_title(%{id: :model}), do: "Choose the model that answers"
  defp prerequisite_title(%{id: :key, met?: true}), do: "An Ask key is active"
  defp prerequisite_title(%{id: :key}), do: "Create an Ask key"
  defp prerequisite_title(%{id: :route, met?: true}), do: "A backend serves the model"
  defp prerequisite_title(%{id: :route}), do: "Route the model to a backend"
  defp prerequisite_title(%{id: :tools, met?: true}), do: "The backend calls tools"
  defp prerequisite_title(%{id: :tools}), do: "Use a backend that calls tools"

  defp prerequisite_detail(%{id: :query}),
    do: "Ask needs the query API to answer from data you can read."

  defp prerequisite_detail(%{id: :enabled}),
    do: "Enable Ask under Settings › Intelligence."

  defp prerequisite_detail(%{id: :model, model: model}) when is_binary(model),
    do: "Questions go to #{Config.display_model(model)}."

  defp prerequisite_detail(%{id: :model}),
    do:
      "Choose a gateway model or a dedicated Intelligence connection for questions and query results."

  defp prerequisite_detail(%{id: :key}),
    do:
      "Ask calls this gateway with its own key, so every question's cost is recorded. " <>
        "Nobody needs to copy it."

  defp prerequisite_detail(%{id: :route, backend_id: backend}) when is_binary(backend),
    do: "Served by #{Config.display_model(backend)}."

  defp prerequisite_detail(%{id: :route, model: model}) when is_binary(model),
    do:
      "No configured backend serves #{Config.display_model(model)}. Choose a reachable Intelligence connection or another gateway model."

  defp prerequisite_detail(%{id: :route}),
    do: "Checked once a model is chosen."

  defp prerequisite_detail(%{id: :tools, met?: true}),
    do: "Ask is set to answer only through its own tool calls, and this backend makes them."

  defp prerequisite_detail(%{id: :tools}),
    do:
      "Ask is set to answer only through tool calls, and this backend reports none. " <>
        "Let Ask fall back to a single query, or choose a model whose backend calls tools."

  attr :item, :map, required: true
  attr :prefix, :string, required: true

  defp prerequisite_action(%{item: %{met?: true}} = assigns), do: ~H""

  defp prerequisite_action(%{item: %{id: :route, model: nil}} = assigns), do: ~H""

  defp prerequisite_action(assigns) do
    assigns = assign(assigns, :target, prerequisite_target(assigns.item.id))

    ~H"""
    <.link
      id={"#{@prefix}-prereq-#{@item.id}-link"}
      navigate={@target.href}
      class="btn btn-outline btn-xs"
    >
      {@target.label}
    </.link>
    """
  end

  defp prerequisite_target(:enabled),
    do: %{
      href: IxwayWeb.Configure.tab_path("intelligence", "ask") <> "#setting-ask-enabled",
      label: "Open the switch"
    }

  defp prerequisite_target(:query),
    do: %{
      href: IxwayWeb.Configure.tab_path("intelligence", "ask") <> "#setting-query-enabled",
      label: "Open query settings"
    }

  defp prerequisite_target(:model),
    do: %{
      href: IxwayWeb.Configure.tab_path("intelligence", "ask") <> "#setting-ask-model",
      label: "Choose a model"
    }

  defp prerequisite_target(:route),
    do: %{
      href: IxwayWeb.Configure.tab_path("intelligence", "connections"),
      label: "Open connections"
    }

  defp prerequisite_target(:key),
    do: %{href: IxwayWeb.Configure.tab_path("intelligence", "ask"), label: "Set up Ask key"}

  defp prerequisite_target(:tools),
    do: %{
      href: IxwayWeb.Configure.tab_path("intelligence", "ask") <> "#setting-ask-mode",
      label: "Change the mode"
    }

  @impl true
  def handle_event(name, params, socket) do
    IxwayWeb.ComponentAccess.event(__MODULE__, name, socket, fn socket ->
      authorized_handle_event(name, params, socket)
    end)
  end

  @impl true
  def handle_async(name, params, socket) do
    IxwayWeb.ComponentAccess.event(__MODULE__, name, socket, fn socket ->
      authorized_handle_async(name, params, socket)
    end)
  end
end
