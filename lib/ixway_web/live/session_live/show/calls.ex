defmodule IxwayWeb.SessionLive.Show.Calls do
  @moduledoc "Tool call rows, program attribution, reported outcomes and the call inspector."

  use IxwayWeb, :html

  import IxwayWeb.SessionLive.Show.Clock, only: [stamp: 2]
  import IxwayWeb.SessionLive.Show.Summary, only: [output_chip: 1]

  alias Ixway.Observe.MCPUsage
  alias IxwayWeb.{Drill, Terms}

  defp ran_under_name(%{ran_under: %{name: name}}), do: name
  defp ran_under_name(_row), do: nil

  defp repeated_only(calls, true), do: Enum.filter(calls, &(&1.repeats > 1))
  defp repeated_only(calls, false), do: calls

  @doc "Distinguishes explicit errors, success, unknown results and unresolved calls."
  @spec tool_status(call :: map()) :: String.t()
  def tool_status(%{is_error: true}), do: "error"
  def tool_status(%{resolved: true, is_error: false}), do: "ok"
  # A result came back but the harness's wire states no outcome and its text
  # follows no recognised convention (ADR-0285). Not "ok".
  def tool_status(%{resolved: true}), do: "unknown"
  def tool_status(_row), do: "no result"

  # A code-mode `exec` call's state is its calls' (ADR-0285): the harness's
  # report on the program itself only says whether and how long it ran.
  defp program?(call), do: Map.get(call, :nested, []) != []

  defp program_outcome(call) do
    verdict =
      case tool_status(call) do
        "unknown" -> "no call reported an outcome"
        "no result" -> nil
        _known -> "from its calls"
      end

    report = Map.get(call, :reported)

    timing =
      cond do
        is_nil(report) ->
          nil

        report.success == false ->
          "program did not run"

        is_integer(report.duration_ms) ->
          "program ran in #{IxwayWeb.DurationText.format(report.duration_ms)}"

        true ->
          nil
      end

    [verdict, timing] |> Enum.filter(&is_binary/1) |> Enum.join(" · ")
  end

  defp reported_summary(report) do
    [
      (is_integer(report.exit_code) && "exit #{report.exit_code}") ||
        (report.success == false && "did not run") ||
        (report.success && "the tool ran, no exit code"),
      is_integer(report.duration_ms) && IxwayWeb.DurationText.format(report.duration_ms),
      report.output_truncated && "output truncated"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" · ")
  end

  defp nested_source("printed"), do: "printed by the program"
  defp nested_source("telemetry"), do: "reported by the harness"

  defp telemetry_disagrees?(call) do
    Map.get(call, :error_source) != "telemetry" and is_boolean(call.is_error) and
      is_boolean(Map.get(call, :reported_error)) and call.is_error != call.reported_error
  end

  attr :call, :map, required: true
  attr :size, :string, default: "badge-xs"

  attr :mode, :atom,
    default: :cell,
    values: [:cell, :line, :detail],
    doc: "a table cell (a quiet dash), a one-line list (nothing) or the call's detail (words)"

  # The one rendering of a call's outcome, so the detail and the table cannot
  # disagree about what a NULL `is_error` means. Only a failure or a missing
  # result is a badge: those are what a reader acts on. Success and an
  # unstated outcome stay quiet, and stay distinct (ADR-0285) — on hover in
  # a table, in words in the detail.
  @doc "Shows the reported outcome without treating an absent result as success."
  @spec call_outcome(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def call_outcome(assigns) do
    assigns = assign(assigns, :status, tool_status(assigns.call))

    ~H"""
    <span :if={@status == "error"} class={["badge badge-error", @size]}>error</span>
    <span
      :if={@status in ~w(ok unknown) and @mode == :cell}
      class="text-base-content/30"
      title={quiet_outcome(@status)}
    >
      —
    </span>
    <span :if={@status in ~w(ok unknown) and @mode == :detail} class="text-base-content/70">
      {quiet_outcome(@status)}
    </span>
    <span
      :if={@status == "no result"}
      class={["badge badge-ghost text-base-content/70", @size]}
      title="No result for this call came back in a later request — an abandoned branch, or a turn still running."
    >
      no result
    </span>
    """
  end

  defp quiet_outcome("ok"), do: "Succeeded"

  defp quiet_outcome("unknown"),
    do: "A result came back; the harness did not say whether the call succeeded."

  attr :id, :string, required: true
  attr :calls, :list, required: true
  attr :session_id, :string, required: true
  attr :open, :boolean, default: false
  attr :via, :atom, default: nil

  # The exact calls behind a turn or a request: one line each, with the same
  # outcome, size and round trip as the Tool calls table, and a ×N badge when
  # the same tool ran on the same argument digest N times in the session — the
  # repeated work. Closed, the summary names the tools and the count.
  @doc "Summarizes the calls behind a turn or a served request."
  @spec call_lines(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def call_lines(assigns) do
    ~H"""
    <.disclosure id={@id} summary={call_names(@calls)} count={length(@calls)} open={@open}>
      <ol class="space-y-0.5 text-xs">
        <li
          :for={call <- @calls}
          id={"#{@id}-#{call.id}"}
          class="flex flex-wrap items-center gap-x-3 gap-y-0.5"
        >
          <.link
            navigate={Drill.to({:session, @session_id, call: call.id}, %{via: @via})}
            class="link link-hover font-medium"
          >
            {call.tool_name || Terms.missing(:tool)}
          </.link>
          <.call_outcome call={call} size="badge-xs" mode={:line} />
          <span class="tabular-nums text-base-content/60">
            {if chars = Map.get(call, :result_chars), do: "#{delimit(chars)} chars", else: "—"}
          </span>
          <.duration ms={Map.get(call, :duration_ms)} />
          <span
            :if={Map.get(call, :repeats, 1) > 1}
            id={"#{@id}-#{call.id}-repeats"}
            class="badge badge-ghost badge-xs font-semibold tabular-nums"
            title="Same tool and arguments, this many times in the session"
          >
            ×{call.repeats}
          </span>
          <.input_toggle call={call} id={"#{@id}-#{call.id}"} />
          <.input_view call={call} id={"#{@id}-#{call.id}"} class="basis-full" />
        </li>
      </ol>
    </.disclosure>
    """
  end

  attr :call, :map, required: true
  attr :id, :string, required: true

  defp input_toggle(assigns) do
    ~H"""
    <button
      type="button"
      id={"#{@id}-input-toggle"}
      phx-click="toggle_call_input"
      phx-value-id={@call.id}
      aria-expanded={to_string(not is_nil(Map.get(@call, :input_view)))}
      class="link link-hover text-base-content/60"
    >
      {if Map.get(@call, :input_view), do: "Hide input", else: "Show input"}
    </button>
    """
  end

  attr :call, :map, required: true
  attr :id, :string, required: true
  attr :class, :string, default: nil

  # The call's arguments, bounded and loaded on demand. Content, so it only
  # ever renders on a content-disclosed page: nothing loads it otherwise.
  defp input_view(assigns) do
    assigns = assign(assigns, :view, Map.get(assigns.call, :input_view))

    ~H"""
    <div :if={@view} id={"#{@id}-input"} class={@class}>
      <p :if={@view == :unavailable} class="text-base-content/60">Input not retained</p>
      <div :if={is_map(@view)}>
        <pre class="max-h-48 overflow-auto whitespace-pre-wrap break-all rounded bg-base-200 p-2 font-mono text-xs"><%= @view.text %></pre>
        <p :if={@view.truncated} class="text-base-content/60">Input truncated</p>
      </div>
    </div>
    """
  end

  # "Read ×4, Bash ×2", in first-seen order.
  defp call_names(calls) do
    names = Enum.map(calls, &(&1.tool_name || Terms.missing(:tool)))
    counts = Enum.frequencies(names)

    names
    |> Enum.uniq()
    |> Enum.map_join(", ", &call_name_count(&1, Map.fetch!(counts, &1)))
  end

  defp call_name_count(name, 1), do: name
  defp call_name_count(name, n), do: "#{name} ×#{n}"

  attr :call, :map, required: true
  attr :session_id, :string, required: true
  attr :window, :map, required: true
  attr :label, :string, default: nil
  attr :outputs, :list, default: []
  attr :first_turn_by_agent, :map, default: %{}
  attr :clock, :string, default: "elapsed"
  attr :via, :atom, default: nil, doc: "the page's origin, which every drill carries (ADR-0216)"

  # One tool call, in full. The row above it is the scan line; this is what
  # the observation plane actually knows about that call — where it sat in
  # the conversation, when it ran, what went in and came back, what it
  # spawned, what it produced, and the two requests at either end of it.
  #
  # Everything here is metadata computed at accretion, never payload
  # (`Ixway.Observe.ToolCall`), so it reads the same in a deployment that
  # retains no content. Absence is stated rather than zeroed: a call with no
  # result has no size and no round trip, and says so.
  defp call_detail(assigns) do
    ~H"""
    <dl class="grid min-w-0 grid-cols-1 gap-x-6 gap-y-3 text-xs @sm:grid-cols-2">
      <div id={"call-detail-#{@call.id}-turn"}>
        <dt class="text-muted">Issuing turn</dt>
        <dd>
          <.short_id
            :if={@call.turn_id}
            value={@call.turn_id}
            href={Drill.to({:session, @session_id, turn: @call.turn_id}, %{via: @via})}
          />
          <span :if={is_nil(@call.turn_id)} class="text-muted">No turn linked</span>
        </dd>
      </div>

      <div id={"call-detail-#{@call.id}-when"}>
        <dt class="text-base-content/60">Issued at</dt>
        <dd class="tabular-nums">
          <span :if={@call.issued_at}>{stamp(@call.issued_at, @clock)}</span>
          <%!--
            No output-side block walk for the issuing response, so nothing
            dates the near end. A round trip from an unknown start would be
            a guess, and this layer does not guess.
          --%>
          <span :if={is_nil(@call.issued_at)} class="text-base-content/60">
            Issue time unavailable
          </span>
          <span :if={@call.duration_ms} class="ml-1">
            · <.duration ms={@call.duration_ms} /> round trip
          </span>
        </dd>
      </div>

      <div id={"call-detail-#{@call.id}-sizes"}>
        <dt class="text-base-content/60">Sizes</dt>
        <dd class="tabular-nums">
          <span :if={@call.input_chars}>{delimit(@call.input_chars)} chars in</span>
          <span :if={is_nil(@call.input_chars)} class="text-base-content/60">input size unknown</span>
          <span class="text-base-content/40">→</span>
          <span :if={@call.result_chars}>{delimit(@call.result_chars)} chars back</span>
          <span :if={is_nil(@call.result_chars)} class="text-muted">
            {if @call.resolved, do: "result size unavailable", else: "no result recorded"}
          </span>
        </dd>
      </div>

      <div id={"call-detail-#{@call.id}-status"}>
        <dt class="text-base-content/60">Outcome</dt>
        <dd class="flex flex-wrap items-center gap-x-2 gap-y-1">
          <.call_outcome call={@call} mode={:detail} />
          <span
            :if={program?(@call)}
            id={"call-detail-#{@call.id}-program-outcome"}
            class="text-xs text-base-content/70 tabular-nums"
          >
            {program_outcome(@call)}
          </span>
          <span
            :if={Map.get(@call, :reported) && !program?(@call)}
            id={"call-detail-#{@call.id}-reported"}
            class="text-xs text-base-content/70 tabular-nums"
          >
            harness reported {reported_summary(@call.reported)}
          </span>
          <span
            :if={Map.get(@call, :error_source) == "telemetry"}
            class="text-xs text-base-content/60"
          >
            (outcome from harness telemetry)
          </span>
          <span
            :if={telemetry_disagrees?(@call)}
            id={"call-detail-#{@call.id}-disagreement"}
            class="text-xs text-warning"
            title="The harness's own report differs from what the wire said; the wire's reading is shown."
          >
            telemetry disagrees
          </span>
        </dd>
      </div>

      <div
        :if={Map.get(@call, :asked_for)}
        id={"call-detail-#{@call.id}-asked-for"}
        class="@lg:col-span-2 @3xl:col-span-3"
      >
        <dt class="text-base-content/60">Asked for</dt>
        <dd><.asked_for id={"call-detail-#{@call.id}-asked"} specifics={@call.asked_for} /></dd>
      </div>

      <div id={"call-detail-#{@call.id}-input-section"} class="@lg:col-span-2 @3xl:col-span-3">
        <dt class="text-base-content/60">Input</dt>
        <dd>
          <.input_toggle call={@call} id={"call-detail-#{@call.id}"} />
          <.input_view call={@call} id={"call-detail-#{@call.id}"} />
        </dd>
      </div>

      <%!--
        A Codex code-mode `exec` call is a program; these are the calls it
        made, in program order (ADR-0285). Names and outcomes are metadata;
        the program's text is never shown here.
      --%>
      <div
        :if={Map.get(@call, :nested, []) != []}
        id={"call-detail-#{@call.id}-program"}
        class="@lg:col-span-2 @3xl:col-span-3"
      >
        <dt class="text-base-content/60">Calls its program made</dt>
        <dd>
          <ol class="mt-1 space-y-1">
            <li
              :for={nested <- @call.nested}
              id={"nested-call-#{nested.id}"}
              class="flex flex-wrap items-center gap-x-2 gap-y-0.5"
            >
              <span class="tabular-nums text-base-content/50">{nested.ordinal + 1}.</span>
              <span class="break-all font-mono">{nested.tool_name}</span>
              <.nested_source_tag nested={nested} />
              <.call_outcome
                call={%{is_error: nested.is_error, resolved: @call.resolved}}
                mode={:cell}
              />
              <span :if={nested.exit_code} class="tabular-nums text-base-content/70">
                exit {nested.exit_code}
              </span>
              <span :if={nested.duration_ms} class="tabular-nums text-base-content/70">
                <.duration ms={nested.duration_ms} />
              </span>
              <span :if={nested.source} class="text-base-content/60">
                {nested_source(nested.source)}
              </span>
            </li>
          </ol>
        </dd>
      </div>

      <%!--
        The sampled call tier's label (ADR-0031). Only threshold-crossing
        calls carry one, and the rest say nothing rather than something
        invented.
      --%>
      <div :if={@label} id={"call-detail-#{@call.id}-label"} class="@lg:col-span-2">
        <dt class="text-base-content/60">What it was doing</dt>
        <dd>{@label}</dd>
      </div>

      <%!--
        A subagent has no page of its own, so the way into its work is the
        first turn of its own lane on this timeline.
      --%>
      <div :if={@call.spawned_agent_id} id={"call-detail-#{@call.id}-subagent"}>
        <dt class="text-base-content/60">Spawned</dt>
        <dd>
          <.link
            :if={@first_turn_by_agent[@call.spawned_agent_id]}
            navigate={
              Drill.to(
                {:session, @session_id, turn: @first_turn_by_agent[@call.spawned_agent_id]},
                %{via: @via}
              )
            }
            class="link link-hover"
          >
            subagent {String.slice(@call.spawned_agent_key || @call.spawned_agent_id, 0, 8)}
          </.link>
          <span :if={is_nil(@first_turn_by_agent[@call.spawned_agent_id])}>
            subagent {String.slice(@call.spawned_agent_key || @call.spawned_agent_id, 0, 8)} — no
            turn of its own recorded
          </span>
        </dd>
      </div>

      <div
        :if={Map.get(@call, :ran_under)}
        id={"call-detail-#{@call.id}-ran-under"}
        class="@lg:col-span-2"
      >
        <dt class="text-base-content/60">Ran under</dt>
        <dd>
          <.ran_under attribution={@call.ran_under} />
          <span class="text-base-content/60">
            · {ran_under_reason(@call.ran_under)}
          </span>
        </dd>
      </div>

      <%!--
        The durable outputs this call produced, amended, pushed, opened or
        merged (ADR-0067) — the attribution read from the call's side.
      --%>
      <div :if={@outputs != []} id={"call-detail-#{@call.id}-outputs"} class="@lg:col-span-2">
        <dt class="text-base-content/60">Produced</dt>
        <dd class="flex flex-wrap gap-1">
          <.output_chip
            :for={output <- @outputs}
            via={@via}
            output={output}
            id={"call-output-#{@call.id}-#{output.id}-#{output.role}"}
          />
        </dd>
      </div>

      <div id={"call-detail-#{@call.id}-requests"} class="@lg:col-span-2">
        <dt class="text-muted">Requests</dt>
        <dd class="flex flex-wrap gap-x-4 gap-y-1">
          <span class="inline-flex items-baseline gap-1.5">
            <span class="text-muted">Issued by</span>
            <.short_id
              :if={@call.issued_request_id}
              value={@call.issued_request_id}
              href={Drill.to({:request, @call.issued_request_id}, %{via: @via})}
            />
            <span :if={is_nil(@call.issued_request_id)}>No request linked</span>
          </span>
          <span class="inline-flex items-baseline gap-1.5">
            <span class="text-muted">Result carried by</span>
            <.short_id
              :if={@call.result_request_id}
              value={@call.result_request_id}
              href={Drill.to({:request, @call.result_request_id}, %{via: @via})}
            />
            <span :if={is_nil(@call.result_request_id)}>No request linked</span>
          </span>
        </dd>
      </div>

      <%!--
        The spawn-verification anchors (`Ixway.Observe.ToolCalls`): one hash
        per brief the call states, which is how a spawn call is matched to the
        subagent it started without retaining a byte of the brief. Several
        when the call fans out — `delegate` states up to three tasks and
        spawns one child per task (ADR-0113).
      --%>
      <div
        :if={@call.prompt_sha256s not in [nil, []]}
        id={"call-detail-#{@call.id}-prompt-hash"}
      >
        <dt class="text-base-content/60">
          {if length(@call.prompt_sha256s) > 1, do: "Brief hashes", else: "Brief hash"}
        </dt>
        <dd class="font-mono text-xs break-all" title={Enum.join(@call.prompt_sha256s, " ")}>
          {Enum.map_join(@call.prompt_sha256s, ", ", &(String.slice(&1, 0, 16) <> "…"))}
        </dd>
      </div>

      <div id={"call-detail-#{@call.id}-use-id"}>
        <dt class="text-base-content/60">Tool use id</dt>
        <dd class="font-mono text-xs break-all">{@call.tool_use_id}</dd>
      </div>

      <%!--
        The old primary link, kept as the secondary one: this call is the
        question, and "every call of this tool" is the wider one next to it.
      --%>
      <div :if={@call.tool_name} id={"call-detail-#{@call.id}-all-calls"} class="@lg:col-span-2">
        <dd>
          <.link
            navigate={
              Drill.to({:tool, @call.tool_name, session: @session_id}, %{
                window: @window,
                via: @via
              })
            }
            class="link link-hover text-base-content/60"
          >
            View {@call.tool_name} in Composition →
          </.link>
        </dd>
      </div>
    </dl>
    """
  end

  # What a call ran under (ADR-0289): the name, a small kind label, and the
  # source and confidence in a title. Names are metadata, so no content gate.
  attr :attribution, :map, default: nil

  @doc "Names the agent or skill associated with a call."
  @spec ran_under(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def ran_under(%{attribution: nil} = assigns) do
    ~H"""
    <span class="text-base-content/30">—</span>
    """
  end

  def ran_under(assigns) do
    ~H"""
    <span class="inline-flex flex-wrap items-baseline gap-1" title={ran_under_reason(@attribution)}>
      <span class="text-xs text-base-content/60">{kind_label(@attribution.kind)}</span>
      <span class="break-all font-mono">{@attribution.name}</span>
    </span>
    """
  end

  attr :call, :map, required: true

  defp tool_source_tag(assigns) do
    ~H"""
    <span
      :if={Map.get(@call, :source)}
      id={"tool-source-#{@call.id}"}
      class={[
        "ml-2 whitespace-nowrap text-xs",
        if(mcp_call?(@call), do: "font-medium text-primary-text", else: "text-muted")
      ]}
      title={@call.tool_name}
    >
      {tool_source_label(@call)}
    </span>
    """
  end

  # A code-mode program that called MCP tools is MCP use, though its own
  # wire tool is a built-in: the tag names the servers its program reached.
  defp mcp_call?(%{source: %{kind: "mcp"}}), do: true
  defp mcp_call?(%{program_servers: [_ | _]}), do: true
  defp mcp_call?(_call), do: false

  attr :nested, :map, required: true

  defp nested_source_tag(assigns) do
    ~H"""
    <span
      :if={match?(%{tool_source: %{kind: "mcp"}}, @nested)}
      id={"nested-source-#{@nested.id}"}
      class="whitespace-nowrap text-xs font-medium text-primary-text"
    >
      {tool_source_label(@nested.tool_source)}
    </span>
    """
  end

  defp tool_source_label(%{program_servers: [_ | _] = servers}),
    do: "MCP · " <> Enum.join(servers, ", ")

  defp tool_source_label(%{operation: %{source: %{} = source}}), do: tool_source_label(source)

  defp tool_source_label(%{source: source}), do: tool_source_label(source)
  defp tool_source_label(%{kind: "mcp", label: label}), do: "MCP · " <> to_string(label)
  defp tool_source_label(%{kind: "mcp_helper"}), do: "MCP helper"
  defp tool_source_label(%{kind: "builtin"}), do: "built-in"
  defp tool_source_label(%{kind: "function"}), do: "function"
  defp tool_source_label(_), do: "unknown"

  # A code-mode program is named by the first call it made (an MCP tool by
  # its own name; the tag carries the server), so a Codex session does not
  # read as a column of `exec`. The wire tool stays beside it as "via exec".
  @doc "Picks the recorded MCP tool or operation name before falling back to the wire name."
  @spec tool_display_name(call :: map()) :: String.t()
  def tool_display_name(%{operation: %{source: %{kind: "mcp", tool: tool}}})
      when is_binary(tool) and tool != "",
      do: tool

  def tool_display_name(%{operation: %{label: label}}), do: label

  def tool_display_name(%{source: %{kind: "mcp", tool: tool}})
      when is_binary(tool) and tool != "",
      do: tool

  def tool_display_name(call), do: call.tool_name || Terms.missing(:tool)

  defp program_note(%{operation: %{more: 0}} = call), do: "via #{call.tool_name}"

  defp program_note(%{operation: %{more: more}} = call),
    do: "+#{more} more · via #{call.tool_name}"

  defp program_note(call), do: ngettext("1 call", "%{count} calls", length(call.nested))

  @doc "Names an invocation kind for the attribution label."
  @spec kind_label(kind :: String.t()) :: String.t()
  def kind_label("agent_type"), do: "agent"
  def kind_label(kind), do: kind

  defp ran_under_reason(%{kind: kind, name: name} = attribution) do
    what = "the #{name} #{kind_label(kind)}"

    how =
      case attribution.source do
        "self" -> "Started #{what}"
        "turn" -> "Followed #{what} in the same turn"
        "spawn" -> "Ran in a subagent spawned under #{what}"
        _other -> "Ran under #{what}"
      end

    case attribution.confidence do
      nil -> how
      confidence -> "#{how} (#{confidence} confidence)"
    end
  end

  attr :tool_calls, :list, required: true
  attr :focus_id, :string, default: nil
  attr :collapsed, :boolean, required: true
  attr :repeated_only?, :boolean, required: true
  attr :labels, :map, required: true

  @doc "Lists calls and enables narrowing to repeated work."
  @spec tool_calls_panel(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def tool_calls_panel(assigns) do
    repeated = Enum.count(assigns.tool_calls, &(&1.repeats > 1))

    rows =
      assigns.tool_calls
      |> repeated_only(assigns.repeated_only?)
      |> sort_rows({:result_chars, :desc}, &Map.get/2)
      |> Enum.map(&Map.put(&1, :intent, assigns.labels[&1.id]))

    assigns = assign(assigns, rows: rows, repeated: repeated)

    ~H"""
    <.panel
      id="tool-calls-panel"
      title="Tool calls"
      subtitle={ngettext("1 recorded call", "%{count} recorded calls", length(@tool_calls))}
      collapsible
      toggle_value="tools"
      collapsed={@collapsed}
    >
      <:actions>
        <button
          :if={@repeated > 0 or @repeated_only?}
          id="toggle-repeated-only"
          type="button"
          phx-click="repeated_only"
          aria-pressed={to_string(@repeated_only?)}
          class={["btn btn-xs", @repeated_only? && "btn-active"]}
        >
          Repeated only <span class="tabular-nums">{delimit(@repeated)}</span>
        </button>
      </:actions>
      <p :if={@rows == []} id="tool-calls-empty" class="px-4 py-3 text-sm text-base-content/60">
        {if @repeated_only?,
          do: "No repeated tool calls.",
          else: "No tool calls recorded for this session yet."}
      </p>
      <.tool_calls_table :if={@rows != []} rows={@rows} focus_id={@focus_id} />
    </.panel>
    """
  end

  attr :rows, :list, required: true
  attr :focus_id, :string, default: nil

  defp tool_calls_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="tool-calls"
      label="Tool calls"
      rows={@rows}
      row_id={& &1.id}
      row_event={&{"select_call", %{"id" => &1.id}}}
      focus_id={@focus_id}
      page_size={5}
      row_height={40}
    >
      <:col :let={call} label="Tool" field={:tool_name} sort={&MCPUsage.operation_label/1} width={142}>
        <span title={call.tool_name}>{tool_display_name(call)}</span>
        <span
          :if={program?(call)}
          id={"tool-via-#{call.id}"}
          class="text-xs font-normal text-base-content/60"
        >
          {program_note(call)}
        </span>
      </:col>
      <:col :let={call} label="Status" field={:status} sort={&tool_status/1} width={112}>
        <.call_outcome call={call} size="badge-sm" />
      </:col>
      <:col :let={call} label="Result size" sort={:result_chars} align="right" width={154}>
        <span :if={is_nil(call.result_chars)} class="text-base-content/30">—</span>
        <span :if={call.result_chars}>{delimit(call.result_chars)} chars</span>
      </:col>
      <:col :let={call} label="Round trip" sort={:duration_ms} align="right" width={154}>
        <.duration ms={call.duration_ms} />
      </:col>
      <:col :let={call} label="Intent" sort={:intent} width={125} grow>
        <span class="text-xs text-base-content/70" title={call.intent}>{call.intent || "—"}</span>
      </:col>
      <:col :let={call} label="Repeats" sort={:repeats} align="right" width={110} hidden>
        <span class="tabular-nums">
          {if call.repeats > 1, do: "×#{call.repeats}", else: "—"}
        </span>
      </:col>
      <:col
        :let={call}
        label="Ran under"
        field={:ran_under}
        sort={&ran_under_name/1}
        width={140}
        hidden
      >
        <span id={"tool-call-#{call.id}-ran-under"}><.ran_under attribution={call.ran_under} /></span>
      </:col>
      <:col :let={call} label="Source" field={:source} sort={&tool_source_label/1} width={130} hidden>
        <.tool_source_tag call={call} />
      </:col>
    </.live_component>
    """
  end

  attr :call, :map, required: true
  attr :session_id, :string, required: true
  attr :window, :map, required: true
  attr :label, :string, default: nil
  attr :outputs, :list, required: true
  attr :first_turn_by_agent, :map, required: true
  attr :clock, :string, required: true
  attr :via, :any, required: true

  @doc "Shows the selected call with the inputs and results available to the viewer."
  @spec tool_call_inspector(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def tool_call_inspector(assigns) do
    ~H"""
    <.inspector_drawer
      id={"tool-call-#{@call.id}"}
      label="Tool call details"
      close={JS.push("close_call") |> JS.focus(to: "#tool-calls [role=grid]")}
    >
      <:title>{tool_display_name(@call)}</:title>
      <:subtitle :if={program?(@call)}>{program_note(@call)}</:subtitle>
      <div id={"call-detail-#{@call.id}"} class="@container min-w-0">
        <.call_detail
          via={@via}
          call={@call}
          session_id={@session_id}
          window={@window}
          label={@label}
          outputs={@outputs}
          first_turn_by_agent={@first_turn_by_agent}
          clock={@clock}
        />
      </div>
    </.inspector_drawer>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :close, JS, required: true, doc: "closes the drawer: the row's own toggle"
  slot :title, required: true
  slot :subtitle
  slot :inner_block, required: true

  # The drawer a Network or MCP row opens at the page's right edge, like
  # Ask's: non-modal, so the table stays usable and another row replaces
  # what it shows. Escape and Close both send the row's toggle; focus moves
  # to the heading on open so a keyboard reader lands in it.
  @doc "Wraps the selected tool, server or network details with a dismiss action."
  @spec inspector_drawer(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def inspector_drawer(assigns) do
    ~H"""
    <aside
      id={@id}
      aria-labelledby={"#{@id}-title"}
      phx-window-keydown={@close}
      phx-key="Escape"
      phx-mounted={JS.focus(to: "##{@id}-title")}
      class="fixed inset-y-0 right-0 z-40 flex w-full flex-col gap-4 overflow-y-auto border-l border-base-300 bg-base-100 p-4 text-sm sm:w-[32rem]"
    >
      <header class="flex items-start justify-between gap-2">
        <div class="min-w-0">
          <h2
            id={"#{@id}-title"}
            tabindex="-1"
            aria-label={@label}
            class="break-all text-lg font-semibold outline-none"
          >
            {render_slot(@title)}
          </h2>
          <p :if={@subtitle != []} class="text-xs text-base-content/60">{render_slot(@subtitle)}</p>
        </div>
        <button
          id={"#{@id}-close"}
          type="button"
          phx-click={@close}
          aria-label="Close"
          class="btn btn-square btn-ghost btn-sm shrink-0"
        >
          <.icon name="hero-x-mark" class="size-5" />
        </button>
      </header>
      {render_slot(@inner_block)}
    </aside>
    """
  end

  attr :id, :string, required: true
  attr :specifics, :map, default: nil

  # A call's query, URL and question, each on its own line. A URL arrives
  # without credentials or fragment and with its query values masked
  # (`NetworkSpecifics.display_url/1`).
  @doc "Shows any available request specifics for the selected operation."
  @spec asked_for(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def asked_for(%{specifics: nil} = assigns) do
    ~H"""
    <span id={@id} class="text-base-content/40" title="Arguments not retained, or none to show">
      —
    </span>
    """
  end

  def asked_for(assigns) do
    ~H"""
    <div id={@id} class="space-y-0.5">
      <div :if={@specifics[:query]}>
        <span class="text-base-content/60">Search</span>
        <span class="font-medium">“{@specifics.query}”</span>
      </div>
      <div :if={@specifics[:allowed_domains]} class="text-base-content/70">
        only {Enum.join(@specifics.allowed_domains, ", ")}
      </div>
      <div :if={@specifics[:blocked_domains]} class="text-base-content/70">
        excluding {Enum.join(@specifics.blocked_domains, ", ")}
      </div>
      <div :if={@specifics[:result_hosts]} class="text-base-content/70">
        results from {Enum.join(@specifics.result_hosts, ", ")}
        <span :if={@specifics[:result_count]} class="tabular-nums">
          ({ngettext("1 result", "%{count} results", @specifics.result_count)})
        </span>
      </div>
      <div :if={@specifics[:url]} class="break-all font-mono">{@specifics.url}</div>
      <div
        :if={@specifics[:prompt]}
        class="line-clamp-3 text-base-content/70"
        title={@specifics.prompt}
      >
        {@specifics.prompt}
      </div>
    </div>
    """
  end
end
