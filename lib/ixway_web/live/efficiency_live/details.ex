defmodule IxwayWeb.EfficiencyLive.Details do
  @moduledoc "Finding and issue evidence, review forms and the accounting behind each estimate."

  use IxwayWeb, :html

  alias Ixway.Org.Gate

  alias IxwayWeb.{DataTable, Drill, FindingsOverview, Terms, TimeText}

  # One row per retained appearance, with where each drills: the tool call in
  # its session's timeline, else the session, else the request. A row whose
  # page refuses the reader has no link (`IxwayWeb.Drill`'s `reader`).
  defp occurrence_rows(detail, ctx) do
    for occurrence <- detail.occurrences do
      session_href = occurrence.session_id && Drill.to({:session, occurrence.session_id}, ctx)

      Map.merge(occurrence, %{
        drill: occurrence_drill(occurrence, ctx),
        session_href: session_href,
        request_href: Drill.to({:request, occurrence.request_id}, ctx)
      })
    end
  end

  defp occurrence_drill(%{session_id: session, tool_call_id: call} = occurrence, ctx)
       when is_binary(session) and is_binary(call),
       do:
         Drill.to({:session, session, call: call}, ctx) ||
           Drill.to({:request, occurrence.request_id}, ctx)

  defp occurrence_drill(%{session_id: session} = occurrence, ctx) when is_binary(session),
    do: Drill.to({:session, session}, ctx) || Drill.to({:request, occurrence.request_id}, ctx)

  defp occurrence_drill(%{request_id: request}, ctx), do: Drill.to({:request, request}, ctx)

  defp issue_summary(issue) do
    findings = metric(issue, "example_count")
    label = if issue.metrics["example_count"] == 1, do: "finding", else: "findings"

    "#{findings} supporting #{label} across #{metric(issue, "distinct_requests")} distinct model requests."
  end

  @doc "Reads the partial flag from either persisted or in-memory coverage."
  @spec partial_coverage?(coverage :: map()) :: boolean()
  def partial_coverage?(coverage),
    do: Map.get(coverage, :partial, Map.get(coverage, "partial", false))

  @definition_type "ixway.tool_definition_exposure"
  @retry_type "ixway.retry_streak"

  defp definition?(finding), do: finding.type_id == @definition_type
  defp retry?(finding), do: finding.type_id == @retry_type
  defp replay?(finding), do: not definition?(finding) and not retry?(finding)

  defp result_title(%{type_id: @definition_type}), do: "Tool definition supplied repeatedly"
  defp result_title(%{type_id: @retry_type}), do: "Same tool call failed repeatedly"
  defp result_title(_finding), do: "Tool result carried forward"

  defp noun(%{type_id: @definition_type}), do: "definition"
  defp noun(%{type_id: @retry_type}), do: "error result"
  defp noun(_finding), do: "result"

  defp guidance(%{type_id: @definition_type}),
    do: [
      "Rarely invoked tools may still be needed for recovery, escalation or later stages. If this definition is needed on every request, record that decision and dismiss the finding.",
      "If it is rarely needed, consider deferred loading, tool search or a smaller toolset. First identify the app or harness assembling the toolset; the tool name alone does not identify who can change it."
    ]

  defp guidance(%{type_id: @retry_type}),
    do: [
      "Some repeats are legitimate: polling a service, or a check run again after an outside change. If these attempts were necessary, record that decision and dismiss the finding.",
      "If the error repeats unchanged, consider clearer tool feedback, a precondition check or a retry bound. Identify the agent or harness issuing the call; the tool name alone does not identify who can change it."
    ]

  defp guidance(_finding),
    do: [
      "Large references and skill instructions may be needed throughout a task. If this result was necessary, record that decision and dismiss the finding.",
      "If only part was needed, consider capping or excerpting the output at the source so the full result never enters history; removing or compacting it later invalidates the cached prefix, and the agent may fetch it again. First identify the app or harness assembling the current request; the original tool name alone does not identify who can change it."
    ]

  defp tool_names(%{"tool_names" => [_ | _] = names}), do: Enum.join(names, ", ")
  defp tool_names(_metrics), do: "A tool"

  defp evidence_title(%{type_id: @retry_type}), do: "What did the attempts return?"
  defp evidence_title(_finding), do: "What was carried forward?"

  defp error_results(%{"distinct_error_results" => 1}), do: "The same error every time"

  defp error_results(%{"distinct_error_results" => n}) when is_integer(n),
    do: "#{n} different error results"

  defp error_results(_metrics), do: "Whether the errors matched is unknown"

  defp recovery_note(%{"operations_since_succeeded" => n}) when is_integer(n) and n > 0,
    do: "The same input has since succeeded; this finding may no longer apply."

  defp recovery_note(_metrics), do: "No success with this input has been observed."

  defp copy_bytes(metrics), do: metrics["result_bytes"] || metrics["definition_bytes"]

  defp exposure_note(%{type_id: @definition_type}),
    do:
      "This counts requests that supplied the definition. Whether the provider loaded it is unknown, and calls outside the observed sessions are not counted, so a definition without observed calls is not shown to be unnecessary."

  defp exposure_note(%{type_id: @retry_type}),
    do:
      "Attempts are counted in conversation order from the agent's own tool calls with an identical input. Retry timing, backoff policy and transport or gateway retries are not observed."

  defp exposure_note(_finding),
    do:
      "This counts requests that included the result in their conversation history. It does not mean the tool ran that many times."

  defp rule_line(%{"type_id" => @definition_type} = config),
    do:
      "Experimental rule: definitions of at least #{display(config["min_definition_bytes"])} stored bytes supplied in #{display(config["min_input_requests"])} distinct input requests. The bounded window can omit earlier or later appearances."

  defp rule_line(%{"type_id" => @retry_type} = config),
    do:
      "Experimental rule: at least #{display(config["min_failed_attempts"])} failed calls with an identical input in one agent and no success observed for that input. The bounded window can omit earlier or later attempts."

  defp rule_line(config),
    do:
      "Experimental rule: #{display(config["min_result_bytes"])} stored bytes across #{display(config["min_input_requests"])} distinct input requests. The bounded window can omit earlier or later appearances."

  defp token_value(metrics) do
    case metrics["token_coverage"] do
      "complete" -> metrics["local_token_occurrences"]
      "partial" -> metrics["known_local_token_occurrences"]
      _ -> nil
    end
  end

  defp attributed_value(metrics) do
    case metrics["attributable_cost_coverage"] do
      "complete" -> metrics["estimated_attributable_input_cost_usd"]
      "partial" -> metrics["known_estimated_attributable_input_cost_usd"]
      _ -> nil
    end
  end

  # An example's sort values are what its cells show: a figure the cell
  # declines to attribute sorts as unknown, never as zero.
  defp exposure_sort(%{metrics: metrics}),
    do: if(attributed?(metrics), do: token_value(metrics))

  defp cost_sort(%{metrics: metrics}),
    do: if(attributed?(metrics), do: metrics |> attributed_value() |> decimal())

  defp attributed?(metrics),
    do: not (Map.has_key?(metrics, "loading_state") or Map.has_key?(metrics, "failed_attempts"))

  defp decimal(value) when is_binary(value), do: DataTable.query_value(value, :decimal)
  defp decimal(value) when is_integer(value), do: Decimal.new(value)
  defp decimal(value) when is_float(value), do: Decimal.from_float(value)
  defp decimal(value), do: value

  defp whole_cost(metrics),
    do: metrics["associated_cost_usd"] || metrics["known_associated_cost_usd"]

  # Requests a figure leaves out for want of a price, for the `+N` badge. A
  # missing figure is not an unpriced one (its usage may be unknown), so only a
  # subtotal carries a count.
  defp unpriced_requests(nil, _metrics, _keys), do: nil

  defp unpriced_requests(_value, metrics, {priced_key, total_key}) do
    with priced when is_integer(priced) <- metrics[priced_key],
         total when is_integer(total) <- metrics[total_key],
         missing when missing > 0 <- total - priced do
      missing
    else
      _ -> nil
    end
  end

  attr :metrics, :map, required: true

  # What the whole requests cost, recorded: Spend on a population of requests.
  defp whole_spend(assigns) do
    assigns = assign(assigns, :value, whole_cost(assigns.metrics))

    ~H"""
    <.money
      amount={@value}
      unpriced_count={
        unpriced_requests(
          @value,
          @metrics,
          {"associated_priced_requests", "associated_total_requests"}
        )
      }
    />
    """
  end

  attr :value, :any, required: true
  attr :metrics, :map, required: true

  # The estimated attributable input cost: dashed, and a subtotal carries the
  # requests it leaves out.
  defp attributable_money(assigns) do
    ~H"""
    <.money
      amount={@value}
      estimated
      unpriced_count={
        unpriced_requests(
          @value,
          @metrics,
          {"attributable_priced_requests", "attributable_total_requests"}
        )
      }
    />
    """
  end

  attr :amount, :any, required: true
  attr :kind, :atom, default: :estimated

  # An avoidable or saved amount from the metrics map, which stores it as a
  # string; absent stays a dash.
  defp metric_money(assigns) do
    ~H"""
    <.money amount={@amount} estimated={@kind == :estimated} />
    <.basis_marker
      :if={!is_nil(@amount)}
      kind={@kind}
    />
    """
  end

  defp accounting_reason(reason) do
    labels = %{
      "content_restricted" => "Content access is restricted",
      "capture_unavailable" => "The request capture is unavailable",
      "unsupported_transport" => "Transport or shaping is unsupported",
      "unsupported_dialect" => "The request format is unsupported",
      "incomplete_input" => "The reconstructed input is incomplete",
      "denominator_budget" => "The bounded input-accounting limit was reached",
      "classification_unavailable" => "Input classification is unavailable",
      "tool_loading_unknown" => "Tool-definition loading is unknown",
      "unsupported_block_type" => "Some input types are unsupported",
      "unsupported_thinking" => "Thinking-block handling is unsupported",
      "content_shape_budget" => "The bounded content-inspection limit was reached",
      "content_unavailable" => "Stored input content is unavailable",
      "malformed_content" => "Stored input content cannot be interpreted",
      "non_text_content" => "The input contains unsupported non-text content",
      "missing_local_tokens" => "Some input blocks lack local token counts",
      "mixed_tokenizers" => "Input blocks use different tokenizer vocabularies",
      "tokenizer_provenance_unknown" => "Tokenizer provenance is unknown",
      "empty_denominator" => "The input has no usable token weight",
      "input_price_incomplete" => "Input usage or recorded input pricing is incomplete",
      "selected_evidence_changed" => "The selected evidence changed",
      "denominator_unavailable" => "Full-input accounting is unavailable"
    }

    Map.get(labels, reason, "Input-cost evidence is unavailable")
  end

  defp accounting_provenance(source) do
    case source do
      "catalog" -> "Catalog"
      "override" -> "Price override"
      "negotiated" -> "Negotiated"
      "amortized" -> "Amortized"
      "tariff" -> "Route price"
      "mixed" -> "Mixed sources"
      _ -> "—"
    end
  end

  @doc "Formats a stored byte count with the shared unit formatter."
  @spec bytes(value :: IxwayWeb.Metric.amount() | nil) :: String.t()
  def bytes(value), do: IxwayWeb.Metric.bytes(value)

  # Hidden and gone are different facts: one is policy, the other retention.
  defp withheld_label("restricted"), do: "Hidden by policy"
  defp withheld_label(_state), do: "Not retained"

  defp content_explanation("restricted", "individual_narratives_disabled"),
    do:
      "Result text and descriptions are hidden because individual narratives are disabled: " <>
        Gate.prose_withheld_reason() <>
        " Your content permission alone does not enable them. The measurements remain available."

  defp content_explanation("restricted", "prose_disabled"),
    do:
      "Result text and descriptions are hidden because prose visibility is disabled (query.prose_visible). The measurements remain available."

  defp content_explanation("restricted", "content_permission"),
    do:
      "Your current permissions do not allow this result's text or description. You can still review its measurements."

  defp content_explanation("restricted", _),
    do:
      "You can see this measurement, but your current permissions or disclosure policy do not allow the result text or its description."

  defp content_explanation(_, _),
    do:
      "The result text is no longer available in retained captures. The measurements remain visible, but cannot tell you whether this context was necessary."

  defp comparison_label(finding),
    do:
      "#{stamp_text(finding.first_seen_at)} · #{bytes(copy_bytes(finding.metrics))} · #{metric(finding, "distinct_requests")} requests"

  @doc "Shows the requested metric or the missing-value marker."
  @spec metric(finding :: map(), key :: String.t()) :: String.t()
  def metric(finding, key), do: display(finding.metrics[key])
  @doc "Groups whole counts and marks missing values."
  @spec display(value :: String.Chars.t() | nil) :: String.t()
  def display(nil), do: "—"
  def display(value) when is_integer(value), do: delimit(value)
  def display(value), do: to_string(value)
  @doc "Expands words in a recorded state."
  @spec state(value :: atom() | String.t()) :: String.t()
  def state(value), do: value |> to_string() |> String.replace("_", " ")
  # In the reader's zone for the page; plain UTC text where a string is wanted
  # (a select option's label).
  @doc "Shows a timestamp in the viewer’s zone, with a UTC fallback."
  @spec stamp_at(value :: DateTime.t() | NaiveDateTime.t() | String.t() | nil) ::
          String.t() | Phoenix.HTML.safe()
  def stamp_at(value), do: value |> instant() |> TimeText.display(:second)
  defp stamp_text(value), do: value |> instant() |> TimeText.format(:second)

  defp instant(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp instant(value), do: value

  defp execution_provenance("first_discovered_in_submitted_history"),
    do: "First discovered in submitted history. First-seen time is discovery, not execution."

  defp execution_provenance("observed_upstream_response"),
    do: "Tool call observed in an upstream response. Execution time remains unknown."

  defp execution_provenance(_),
    do: "Execution provenance is unavailable. First-seen time does not establish execution."

  attr :metrics, :map, required: true

  # Tool definitions record supplied bytes only: provider loading is unknown,
  # so their tokens and cost are deliberately not attributed.
  @doc "Shows estimated tokens and coverage for an attributable finding."
  @spec token_exposure(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def token_exposure(%{metrics: %{"loading_state" => _}} = assigns), do: not_attributed(assigns)

  def token_exposure(%{metrics: %{"failed_attempts" => _}} = assigns),
    do: not_attributed(assigns)

  def token_exposure(assigns) do
    assigns = assign(assigns, :value, token_value(assigns.metrics))

    ~H"""
    <div class="efficiency-token-exposure">
      <span :if={is_nil(@value)} class="font-medium">—</span>
      <span :if={!is_nil(@value)} class="font-medium"><.token_count count={@value} />
      est. tokens<span :if={@metrics["token_coverage"] == "partial"}> · known subtotal</span></span>
      <p
        :if={@metrics["token_coverage"] == "mixed_tokenizers"}
        class="mt-1 text-xs text-base-content/60"
      >
        Mixed tokenizer vocabularies cannot be added.
      </p>
      <p class="mt-1 text-xs text-base-content/60">Stored-representation estimate</p>
      <p class="mt-1 text-xs text-base-content/60">
        {display(@metrics["token_counted_positions"])} / {display(@metrics["token_total_positions"])} input positions counted
      </p>
    </div>
    """
  end

  attr :metrics, :map, required: true
  attr :contextual, :boolean, default: false

  @doc "Shows the attributable input estimate or explains missing attribution."
  @spec attributable_cost(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def attributable_cost(%{metrics: %{"loading_state" => _}} = assigns),
    do: not_attributed(assigns)

  def attributable_cost(%{metrics: %{"failed_attempts" => _}} = assigns),
    do: not_attributed(assigns)

  def attributable_cost(assigns) do
    assigns = assign(assigns, :value, attributed_value(assigns.metrics))

    ~H"""
    <div class="efficiency-attributable-cost">
      <span class="font-medium"><.attributable_money value={@value} metrics={@metrics} /></span>
      <p class="mt-1 text-xs text-base-content/60">
        {display(@metrics["attributable_priced_requests"])} / {display(
          @metrics["attributable_total_requests"]
        )} requests estimated
      </p>
      <p
        :if={@contextual and is_nil(@metrics["estimated_attributable_input_cost_usd"])}
        class="efficiency-whole-request-cost mt-2 text-xs text-base-content/60"
      >
        {Terms.measure(:spend)} on whole requests: <.whole_spend metrics={@metrics} />
      </p>
    </div>
    """
  end

  defp not_attributed(assigns) do
    ~H"""
    <div class="efficiency-not-attributed">
      <span class="font-medium">Not attributed</span>
      <p :if={@metrics["loading_state"]} class="mt-1 text-xs text-base-content/60">
        Provider loading {state(@metrics["loading_state"])}
      </p>
      <p :if={@metrics["failed_attempts"]} class="mt-1 text-xs text-base-content/60">
        Attempt count only
      </p>
    </div>
    """
  end

  attr :metrics, :map, required: true

  defp accounting_limits(assigns) do
    ~H"""
    <details class="efficiency-accounting-limits mt-4 space-y-2 text-xs text-base-content/70">
      <summary class="cursor-pointer font-medium">How these figures are estimated</summary>
      <p>
        Local weights include canonical encoding. Provider billing uses separate counts.
        Method {display(@metrics["token_method"])} · Tokenizer {display(@metrics["tokenizer"])}
      </p>
      <p>
        Ixway allocates recorded request input cost by each result’s share of fully reconstructed local token weights.
      </p>
      <p>
        The prompt rate blends cache hits and writes. The result's cache location is unknown.
      </p>
      <p>
        This estimate cannot establish avoidable spending or verified savings.
      </p>
      <p>
        The {display(@metrics["attributable_cost_method"])} method reports subtotals only for counted or priced requests.
      </p>
      <p>
        Unsupported transport or tool definitions, limited visibility, missing counts, usage or input prices can prevent estimation.
      </p>
      <ul :if={map_size(@metrics["attributable_cost_reasons"] || %{}) > 0} class="list-disc pl-4">
        <li :for={{reason, count} <- Enum.sort(@metrics["attributable_cost_reasons"] || %{})}>
          {accounting_reason(reason)}: {display(count)} {if count == 1,
            do: "request",
            else: "requests"}.
        </li>
      </ul>
      <p :if={map_size(@metrics["attributable_cost_provenance"] || %{}) > 0}>
        Attributable input-price sources:
        <span :for={{source, count} <- Enum.sort(@metrics["attributable_cost_provenance"] || %{})}>
          {accounting_provenance(source)} ({display(count)} requests).
        </span>
      </p>
      <p :if={map_size(@metrics["associated_cost_provenance"] || %{}) > 0}>
        Whole-request price sources:
        <span :for={{source, count} <- Enum.sort(@metrics["associated_cost_provenance"] || %{})}>
          {accounting_provenance(source)} ({display(count)} requests).
        </span>
      </p>
      <p>
        Whole-request spend includes other inputs and output. Pricing covers {display(
          @metrics["associated_priced_requests"]
        )} / {display(@metrics["associated_total_requests"])} requests.
      </p>
      <p>
        Use this total only for context. It cannot measure a result’s cost or savings.
      </p>
      <p>
        Provider-reported input tokens across whole requests:
        <.token_count count={
          @metrics["provider_input_tokens"] || @metrics["provider_input_known_tokens"]
        } /><span :if={
          is_nil(@metrics["provider_input_tokens"]) and
            not is_nil(@metrics["provider_input_known_tokens"])
        }> known subtotal</span>. Usage coverage: {display(@metrics["provider_usage_requests"])} / {display(
          @metrics["distinct_requests"]
        )} requests.
      </p>
    </details>
    """
  end

  attr :detail, :map, required: true
  attr :review_form, :any, required: true
  attr :via, :atom, default: nil, doc: "the page's origin, which its drills carry (ADR-0216)"

  @doc "Renders the issue, its accessible examples and review history."
  @spec issue_detail(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def issue_detail(assigns) do
    ~H"""
    <section id="efficiency-issue-detail" class="space-y-5">
      <.link navigate={~p"/efficiency?project_id=#{@detail.issue.project_id}"} class="link text-sm">All findings for this project</.link>
      <header class="rounded-box border border-base-300 bg-base-100 p-5 space-y-3">
        <div class="flex flex-wrap justify-between gap-3">
          <h2 class="text-xl font-semibold">{@detail.issue.title}</h2>
          <FindingsOverview.review_badge
            id="efficiency-issue-state"
            state={@detail.issue.review_state}
          />
        </div>
        <p class="text-sm">{issue_summary(@detail.issue)}</p>
        <div id="efficiency-issue-exposure" class="grid gap-4 text-sm sm:grid-cols-2">
          <div>
            <p class="font-medium">Estimated token exposure</p><.token_exposure metrics={
              @detail.issue.metrics
            } />
            <p class="mt-1 text-xs text-base-content/60">
              {bytes(@detail.issue.metrics["stored_byte_occurrences"])} stored bytes across appearances
            </p>
          </div>
          <div>
            <p class="font-medium">
              Attributable input cost <.basis_marker kind={:estimated} class="badge-xs" />
            </p><.attributable_cost
              metrics={@detail.issue.metrics}
              contextual
            />
          </div>
        </div>
        <p
          :if={partial_coverage?(@detail.coverage)}
          id="efficiency-issue-partial"
          class="text-sm text-warning"
        >
          Partial evidence includes only retained findings within your current access. Project totals may differ.
        </p>
        <p id="efficiency-issue-scope" class="text-xs text-base-content/70">
          {@detail.issue.scope_label}
        </p>
        <p id="efficiency-issue-recommendation" class="text-sm">{@detail.issue.recommendation}</p>
        <button
          id="efficiency-issue-prompt"
          type="button"
          phx-click="preview_prompt"
          phx-value-kind="issue"
          phx-value-id={@detail.issue.id}
          class="btn btn-sm"
        >Preview improvement prompt</button>

        <p
          :if={@detail.issue.evidence_changed}
          id="efficiency-issue-evidence-changed"
          class="text-sm text-warning"
        >
          Evidence changed since this review. Your decision remains recorded. Review the updated findings before deciding again.
        </p>
        <p
          :if={@detail.issue.review_origin == "examples"}
          id="efficiency-issue-review-origin"
          class="text-sm text-base-content/70"
        >
          This review state reflects prior finding reviews, not a unified decision on the finding group.
        </p>
        <details id="efficiency-issue-measurements">
          <summary class="cursor-pointer text-sm font-medium">
            Combined measurements and limits
          </summary>
          <dl class="mt-3 grid gap-3 text-sm sm:grid-cols-3">
            <div>
              <dt class="text-base-content/60">Distinct tool results</dt><dd>
                {metric(@detail.issue, "result_count")}
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">Distinct requests</dt><dd>
                {metric(@detail.issue, "distinct_requests")}
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">Input positions</dt><dd>
                {metric(@detail.issue, "positions")}
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">Stored bytes across appearances</dt><dd>
                {bytes(@detail.issue.metrics["stored_byte_occurrences"])}
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">{Terms.measure(:spend)} on whole requests</dt><dd>
                <.whole_spend metrics={@detail.issue.metrics} />
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">{Terms.measure(:avoidable)}</dt><dd>
                <.metric_money amount={@detail.issue.metrics["avoidable_cost_usd"]} />
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">{Terms.measure(:saved)}</dt><dd>
                <.metric_money
                  amount={@detail.issue.metrics["verified_savings_usd"]}
                  kind={:measured}
                />
              </dd>
            </div>
          </dl>
          <.accounting_limits metrics={@detail.issue.metrics} />
          <p class="mt-3 text-xs text-base-content/60">
            Findings can share requests and positions. Never add totals across groups or interventions.
          </p>
          <p class="mt-2 text-xs text-base-content/60">
            Stored bytes cannot establish billed tokens. Costs cover whole requests. Unknown amounts stay unknown.
          </p>
          <p class="mt-3 text-xs text-base-content/60">
            Scope groups evidence. It does not identify the app, harness or person responsible for changes.
          </p>
          <p class="mt-2 text-xs text-base-content/60">
            Replayed history cannot prove fresh tool executions. Consider retaining essential references and skill instructions.
          </p>
        </details>
      </header>

      <.panel
        title="Supporting findings"
        subtitle="Each opens its evidence"
      >
        <div class="px-4 pt-4 text-sm text-base-content/70">
          <p id="efficiency-issue-examples-coverage">
            Showing {display(@detail.coverage[:examples_shown])} of {display(
              @detail.coverage[:examples_total]
            )} supporting findings.
          </p>
          <p
            :if={@detail.coverage[:examples_limit_reached]}
            id="efficiency-issue-examples-limited"
            class="mt-2"
          >
            The findings list is limited. Combined totals include retained findings beyond this list.
          </p>
          <p
            :if={@detail.coverage[:examples_partial]}
            id="efficiency-issue-examples-partial"
            class="mt-2 text-warning"
          >
            The display limit hides some evidence per finding. Combined totals can include more evidence.
          </p>
        </div>
        <p
          :if={@detail.examples == []}
          id="efficiency-issue-examples-empty"
          class="px-4 py-8 text-center text-base-content/60"
        >
          No retained findings are available under your current access.
        </p>
        <p :if={@detail.examples != []} class="px-4 py-3 text-xs text-base-content/60">
          Finding rows can overlap. Use the combined exposure above for the total.
        </p>
        <.live_component
          :if={@detail.examples != []}
          module={DataTable}
          id="efficiency-issue-examples"
          rows={@detail.examples}
          row_id={& &1.id}
          row_drill={&Drill.to({:finding, &1.id}, %{via: @via})}
        >
          <:col
            :let={example}
            label={String.capitalize(noun(@detail.issue))}
            sort={&result_title/1}
            field={:title}
          >
            <span class="font-medium">{result_title(example)}</span>
            <p class="mt-1 text-xs text-base-content/60">
              {bytes(copy_bytes(example.metrics))} stored per copy
            </p>
          </:col>
          <:col
            :let={example}
            label="Requests"
            sort={& &1.metrics["distinct_requests"]}
            field={:requests}
            align="right"
            class="is-num"
          >
            {metric(example, "distinct_requests")}
          </:col>
          <:col
            :let={example}
            label="Est. token exposure"
            sort={&exposure_sort/1}
            field={:exposure}
            align="right"
            class="is-num"
          >
            <.token_exposure metrics={example.metrics} /><p class="mt-1 text-xs text-base-content/60">
              {bytes(example.metrics["stored_byte_occurrences"])} stored bytes
            </p>
          </:col>
          <:col
            :let={example}
            label="Attributable input cost"
            sort={&cost_sort/1}
            field={:input_cost}
            align="right"
            class="is-num"
          >
            <.attributable_cost metrics={example.metrics} contextual />
          </:col>
          <:col :let={example} label="First / last seen" sort={:first_seen_at}>
            <div class="whitespace-nowrap text-xs text-base-content/70">
              <div>First: {stamp_at(example.first_seen_at)}</div>
              <div>Last: {stamp_at(example.last_seen_at)}</div>
            </div>
          </:col>
          <:col :let={example} label="Review" sort={&state(&1.review_state)} field={:review_state}>
            <FindingsOverview.review_badge state={example.review_state} />
          </:col>
        </.live_component>
      </.panel>

      <.panel
        title="Review this finding group"
        subtitle="One decision for the group"
      >
        <:info label="About finding group reviews">
          One decision for the grouped evidence; prior finding reviews stay intact.
        </:info>
        <div class="p-4">
          <.form
            :if={@detail.can_review}
            for={@review_form}
            id="efficiency-issue-review"
            phx-submit="issue_review"
            class="space-y-3"
          >
            <.input field={@review_form[:expected_revision]} type="hidden" />
            <.input field={@review_form[:evidence_revision]} type="hidden" />
            <.input
              field={@review_form[:status]}
              type="select"
              label="Review decision"
              options={[
                {"Reviewed", "reviewed"},
                {"Dismissed — necessary or not actionable", "dismissed"},
                {"Resolved — intervention recorded", "resolved"},
                {"Reopen", "open"}
              ]}
            />
            <.input
              field={@review_form[:rationale]}
              type="textarea"
              label="Notes"
              required
              maxlength="2000"
            />
            <.input
              field={@review_form[:remediation_ref]}
              label="Change or task reference (optional)"
              maxlength="500"
            />
            <p class="text-xs text-base-content/60">Resolving does not certify savings.</p>
            <button class="btn btn-primary btn-sm" phx-disable-with="Saving…">Save finding group review</button>
          </.form>
          <p
            :if={!@detail.can_review}
            id="efficiency-issue-review-unavailable"
            class="text-sm text-base-content/60"
          >
            A unified review requires current authority over all evidence in this finding group.
          </p>
        </div>
      </.panel>
      <.panel
        title="Finding group review history"
        subtitle="Earlier decisions preserved"
      >
        <div id="efficiency-issue-review-history" class="space-y-3 p-4">
          <p :if={@detail.reviews == []} class="text-sm text-base-content/60">
            No unified reviews recorded.
          </p>
          <p
            :if={Enum.any?(@detail.reviews, &is_nil(&1.rationale))}
            class="text-sm text-base-content/60"
          >
            Review notes and change references are withheld by current disclosure or retention policy.
          </p>
          <article :for={review <- @detail.reviews} class="border-b border-base-300 pb-3 text-sm">
            <p class="font-medium">Revision {review.revision} · {state(review.status)}</p>
            <p :if={review.rationale}>{review.rationale}</p>
            <p :if={review.remediation_ref}>Change reference: {review.remediation_ref}</p>
            <p class="mt-1 text-xs text-base-content/60">{stamp_at(review.inserted_at)}</p>
          </article>
        </div>
      </.panel>
    </section>
    """
  end

  attr :detail, :map, required: true
  attr :evidence, :any, default: nil
  attr :review_form, :any, required: true
  attr :compare_form, :any, required: true

  attr :ctx, :map,
    required: true,
    doc: """
    the drill context: the page's origin (ADR-0216), the reader, and the
    sessions and requests whose pages admit them
    """

  @doc "Renders a finding with its allowed evidence and review actions."
  @spec finding_detail(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def finding_detail(assigns) do
    assigns = assign(assigns, :rows, occurrence_rows(assigns.detail, assigns.ctx))

    ~H"""
    <section id="efficiency-detail" class="space-y-5">
      <.link
        :if={@detail.finding.issue_id}
        id="efficiency-parent-recommendation"
        navigate={Drill.to({:issue, @detail.finding.issue_id}, %{via: @ctx.via})}
        class="link text-sm"
      >Back to finding group</.link>
      <header class="rounded-box border border-base-300 bg-base-100 p-5 space-y-4">
        <div class="flex flex-wrap items-center justify-between gap-3">
          <h2 class="text-xl font-semibold">{result_title(@detail.finding)}</h2>
          <div class="flex items-center gap-2">
            <FindingsOverview.review_badge state={@detail.finding.review_state} />
            <button
              id="efficiency-finding-prompt"
              type="button"
              phx-click="preview_prompt"
              phx-value-kind="finding"
              phx-value-id={@detail.finding.id}
              class="btn btn-sm"
            >Preview improvement prompt</button>
          </div>
        </div>
        <.fact_list id="efficiency-explanation">
          <:item label="Requests">
            {metric(@detail.finding, "distinct_requests")}
            <.info label="About these counts">{exposure_note(@detail.finding)}</.info>
          </:item>
          <:item label={String.capitalize(noun(@detail.finding)) <> " size"}>
            {bytes(copy_bytes(@detail.finding.metrics))} per copy
          </:item>
          <:item label="First seen">{stamp_at(@detail.finding.first_seen_at)}</:item>
          <:item label="Last seen">{stamp_at(@detail.finding.last_seen_at)}</:item>
        </.fact_list>
        <.fact_list
          :if={definition?(@detail.finding)}
          id="efficiency-definition-exposure"
        >
          <:item label="Provider loading">
            {state(@detail.finding.metrics["loading_state"])}
          </:item>
          <:item label="Same-name calls">
            {metric(@detail.finding, "same_name_invocations")} across {metric(
              @detail.finding,
              "supplying_sessions"
            )} supplying sessions
          </:item>
          <:item label="Sessions without a call">
            {metric(@detail.finding, "supplied_without_observed_invocation")} of {metric(
              @detail.finding,
              "supplied_definition_sessions"
            )}
          </:item>
        </.fact_list>
        <.fact_list :if={retry?(@detail.finding)} id="efficiency-retry-attempts">
          <:item label="Tool">{tool_names(@detail.finding.metrics)}</:item>
          <:item label="Failed attempts">
            {metric(@detail.finding, "failed_attempts")} with one input
          </:item>
          <:item label="Input">identical each time; not displayed</:item>
          <:item label="Error results">{error_results(@detail.finding.metrics)}</:item>
          <:item label="Recovery">{recovery_note(@detail.finding.metrics)}</:item>
        </.fact_list>
        <.fact_list :if={replay?(@detail.finding)} id="efficiency-finding-exposure">
          <:item label="Token exposure"><.token_exposure metrics={@detail.finding.metrics} /></:item>
          <:item label="Attributable input cost">
            <.attributable_cost metrics={@detail.finding.metrics} contextual />
          </:item>
        </.fact_list>
        <p :if={@detail.finding.observation_state != "active"} class="text-sm text-warning">
          Some original evidence is no longer retained.
          <.info label="About missing evidence">
            A lower retained count does not establish improvement.
          </.info>
        </p>
      </header>

      <.panel
        id="efficiency-evidence-panel"
        title={evidence_title(@detail.finding)}
        subtitle="Retained content"
      >
        <:info label="About this evidence">
          The excerpt is read from a retained request through your current access, up to 8 KiB.
        </:info>
        <div class="space-y-4 p-4">
          <.fact_list :if={@detail.tools != []} id="efficiency-tools">
            <:item label="Tools">{Enum.join(@detail.tools, ", ")}</:item>
          </.fact_list>
          <div :if={@evidence} id="efficiency-evidence" class="rounded-box bg-base-200 p-4">
            <h3 class="font-medium">
              {String.capitalize(noun(@detail.finding))} included in the request at {stamp_at(
                @evidence.requested_at
              )}
            </h3>
            <p class="mt-1 text-xs text-base-content/70">
              {bytes(@evidence.stored_bytes)} per copy<span :if={@evidence.truncated}> · Showing a shortened excerpt</span><span :if={
                @evidence.non_text_omitted
              }> · Non-text content omitted</span>
            </p>
            <pre
              :if={@evidence.text}
              class="mt-3 max-h-80 overflow-auto whitespace-pre-wrap break-words text-sm"
            >{@evidence.text}</pre>
            <p :if={!@evidence.text} class="mt-2 text-sm">
              No readable {noun(@detail.finding)} text is available for this request.
            </p>
          </div>
          <p :if={is_nil(@evidence)} id="efficiency-metadata-only" class="text-sm">
            <span class="badge badge-ghost">{withheld_label(@detail.content_state)}</span>
            <.info label="Why this is not shown">
              {content_explanation(@detail.content_state, @detail.content_restriction)}
            </.info>
          </p>
          <.disclosure
            :if={@detail.labels != []}
            id="efficiency-labels"
            summary="Existing description"
          >
            <p :for={label <- @detail.labels}>{label.summary}</p>
          </.disclosure>
        </div>
      </.panel>

      <.panel
        id="efficiency-appearances"
        title="Occurrences"
        subtitle={"#{delimit(length(@rows))} places · #{metric(@detail.finding, "distinct_requests")} requests"}
      >
        <:info label="About appearances">
          Each row is one place in a request's input. A request can hold it more than once; those
          places are not separate requests or executions.
        </:info>
        <div :if={@rows == []} class="px-4 py-6 text-sm text-base-content/60">
          No retained appearances under your current access.
        </div>
        <.live_component
          :if={@rows != []}
          module={DataTable}
          id="efficiency-occurrences"
          rows={@rows}
          row_id={& &1.id}
          row_drill={& &1.drill}
          sort={{:requested_at, :asc}}
        >
          <:col :let={row} label="Request time" sort={:requested_at}>
            {stamp_at(row.requested_at)}
          </:col>
          <:col :let={row} label="Tool" sort={&(&1.tool_name || "")} field={:tool_name}>
            <span :if={row.tool_name}>{row.tool_name}</span>
            <span :if={is_nil(row.tool_name)} class="text-base-content/60">unknown tool</span>
            <span :if={row.failed} class="badge badge-warning badge-sm ml-1">failed</span>
          </:col>
          <:col :let={row} label="Size" sort={:stored_bytes} align="right">
            {bytes(row.stored_bytes)}
          </:col>
          <:col :let={row} label="Session" sort={&(&1.session_id || "")} field={:session_id}>
            <.short_id
              value={row.session_id}
              href={row.session_href}
            />
          </:col>
          <:col :let={row} label="Request" sort={:request_id}>
            <.short_id
              value={row.request_id}
              href={row.request_href}
            />
          </:col>
          <:col :let={row} label="Position" sort={:position} align="right">
            {display(row.position)}
          </:col>
          <:col :let={row} label="Content">
            <button
              :if={@detail.content_visible and row.content_available}
              type="button"
              phx-click="evidence"
              phx-value-id={row.id}
              class="btn btn-xs btn-ghost"
            >Show above</button>
            <span
              :if={!@detail.content_visible or !row.content_available}
              class="text-base-content/60"
            >{if @detail.content_visible,
              do: "Not retained",
              else: withheld_label(@detail.content_state)}</span>
          </:col>
        </.live_component>
      </.panel>

      <.disclosure id="efficiency-guidance" summary="What to check">
        <div class="space-y-3 text-sm">
          <p :for={line <- guidance(@detail.finding)}>{line}</p>
          <p>
            Avoidability and savings stay unknown. Compare later work and its outcome before
            claiming an improvement.
          </p>
        </div>
      </.disclosure>

      <.disclosure id="efficiency-measurements" summary="How this is measured">
        <p id="efficiency-finding-id" class="break-all text-xs text-base-content/60">
          Finding {@detail.finding.id}
        </p>
        <.fact_list id="efficiency-confidence" class="mt-3">
          <:item label="Observation">{state(@detail.finding.observation_confidence)}</:item>
          <:item label="Avoidability">{state(@detail.finding.avoidability_confidence)}</:item>
          <:item label="Verification">{state(@detail.finding.verification_state)}</:item>
          <:item label="Evidence availability">
            <span id="efficiency-evidence-status">{state(@detail.finding.observation_state)}</span>
          </:item>
        </.fact_list>
        <.fact_list id="efficiency-metrics" class="mt-4">
          <:item label="Requests / input positions">
            {metric(@detail.finding, "distinct_requests")} / {metric(@detail.finding, "positions")}
          </:item>
          <:item label="Stored byte-occurrences">
            {metric(@detail.finding, "stored_byte_occurrences")}
          </:item>
          <:item label="Token counting method">{metric(@detail.finding, "token_method")}</:item>
          <:item label="Request input usage (tokens)">
            <.token_count count={@detail.finding.metrics["provider_input_tokens"]} />
          </:item>
          <:item label={"#{Terms.measure(:spend)} on whole requests"}>
            <.whole_spend metrics={@detail.finding.metrics} />
          </:item>
          <:item label={Terms.measure(:avoidable)}>
            <.metric_money amount={@detail.finding.metrics["avoidable_cost_usd"]} />
          </:item>
          <:item label={Terms.measure(:saved)}>
            <.metric_money amount={@detail.finding.metrics["verified_savings_usd"]} kind={:measured} />
          </:item>
        </.fact_list>
        <.accounting_limits :if={replay?(@detail.finding)} metrics={@detail.finding.metrics} />
        <.fact_list id="efficiency-cost-coverage" class="mt-4">
          <:item label="Pricing coverage">
            {metric(@detail.finding, "priced_requests")} of {metric(
              @detail.finding,
              "distinct_requests"
            )} requests
          </:item>
          <:item label="Cache reports">
            {Enum.map_join(
              @detail.finding.metrics["cache_classes"] || %{},
              ", ",
              fn {kind, count} -> "#{kind}: #{display(count)}" end
            )}
          </:item>
        </.fact_list>
        <p class="mt-3 text-xs text-base-content/60">
          Exposure cannot establish billed tokens. Costs include whole requests. Never sum overlapping findings.
        </p>
      </.disclosure>

      <details id="efficiency-provenance" class="rounded-box border border-base-300 bg-base-100 p-5">
        <summary class="cursor-pointer text-sm font-medium">
          Detection method and evidence limits
        </summary>
        <.panel
          title="Assessment provenance"
          subtitle="Observed, not judged"
        >
          <:info label="About assessment provenance">
            Observation confidence is separate from whether the exposure is avoidable.
          </:info>
          <div class="space-y-4 p-4">
            <article :for={assessment <- @detail.assessments} class="text-sm">
              <p class="font-medium">Revision {assessment.revision} · {assessment.source}</p>
              <p class="mt-1">{assessment.claim}</p>
              <p id={"efficiency-execution-provenance-#{assessment.revision}"} class="mt-2 text-sm">
                {execution_provenance(assessment.execution_provenance)} First seen: {stamp_at(
                  assessment.first_seen_at
                )}.
              </p>
              <p class="mt-2 text-xs text-base-content/60">
                Observed window: {stamp_at(assessment.window_start)} to {stamp_at(
                  assessment.window_end
                )}
              </p>
              <div
                id={"efficiency-coverage-#{assessment.revision}"}
                class="mt-3 rounded-box bg-base-200 p-3"
              >
                <p :if={assessment.coverage["partial"]} class="font-medium text-warning">
                  Coverage is partial or withheld. These counts do not represent all project activity.
                </p>
                <p :if={assessment.coverage["scope"]} class="mb-2 text-xs text-base-content/60">
                  {assessment.coverage["scope"]}
                </p>
                <p>
                  {display(assessment.coverage["eligible_requests_selected"])} eligible requests selected; {display(
                    assessment.coverage["matched_paired_positions"]
                  )} paired positions.
                </p>
                <p>
                  {display(assessment.coverage["requests_with_usage"])} requests with usage; {display(
                    assessment.coverage["requests_with_cost_lines"]
                  )} with cost lines; {display(
                    assessment.coverage["requests_without_derived_identity"]
                  )} without reconstructed identity.
                </p>
                <p class="mt-1 text-xs text-base-content/60">
                  {rule_line(assessment.config)}
                </p>
              </div>
              <p class="mt-1 break-all text-xs text-base-content/60">
                Method {assessment.method_version} · configuration {assessment.config_revision}
              </p>
              <ul class="mt-2 list-disc space-y-1 pl-5">
                <li :for={limitation <- assessment.limitations}>{limitation}</li>
              </ul>
            </article>
          </div>
        </.panel>
      </details>

      <div class="grid gap-5 lg:grid-cols-2">
        <.panel
          title="Review this finding"
          subtitle="This finding only"
        >
          <:info label="About finding reviews">
            This decision applies only to this finding, not the finding group.
          </:info>
          <div class="p-4">
            <.form
              :if={@detail.can_review}
              for={@review_form}
              id="efficiency-review"
              phx-submit="review"
              class="space-y-3"
            >
              <.input field={@review_form[:expected_revision]} type="hidden" />
              <.input
                field={@review_form[:status]}
                type="select"
                label="Review decision"
                options={[
                  {"Reviewed", "reviewed"},
                  {"Dismissed — necessary or not actionable", "dismissed"},
                  {"Resolved — intervention recorded", "resolved"},
                  {"Reopen", "open"}
                ]}
              />
              <.input
                field={@review_form[:rationale]}
                type="textarea"
                label="Notes"
                required
                maxlength="2000"
              />
              <.input
                field={@review_form[:remediation_ref]}
                label="Change or task reference (optional)"
                maxlength="500"
                placeholder="Ticket, change, or experiment reference"
              />
              <p class="text-xs text-base-content/60">Resolving never certifies savings.</p>
              <button class="btn btn-primary btn-sm" phx-disable-with="Saving…">Save review</button>
            </.form>
            <p
              :if={!@detail.can_review}
              id="efficiency-review-unavailable"
              class="text-sm text-base-content/60"
            >
              Review requires current authority over this finding’s project and connection.
            </p>
          </div>
        </.panel>
        <.panel
          title="Compare later work"
          subtitle="This finding only"
        >
          <:info label="About comparisons">
            A smaller input does not establish an equivalent outcome or aggregate savings.
          </:info>
          <div class="p-4">
            <.form
              :if={@detail.can_review}
              for={@compare_form}
              id="efficiency-compare"
              phx-submit="compare"
              class="space-y-3"
            >
              <.input field={@compare_form[:expected_revision]} type="hidden" />
              <.input
                field={@compare_form[:later_finding_id]}
                type="select"
                label="Later result to compare"
                options={[
                  {"Choose later work", ""}
                  | Enum.map(@detail.comparison_options, &{comparison_label(&1), &1.id})
                ]}
                required
              />
              <.input
                field={@compare_form[:rationale]}
                type="textarea"
                label="Comparison basis"
                required
                maxlength="2000"
              />
              <p
                :if={@detail.comparison_options == []}
                id="efficiency-no-comparison"
                class="text-sm text-base-content/60"
              >
                No later findings are available for this project and connection. Scan later work after recording your change.
              </p>
              <p class="text-xs text-base-content/60">
                Record a change reference in your review first.
                <.info label="About comparing">
                  Choosing a result does not establish comparable work. Missing outcome, cache,
                  retry, latency or cost evidence leaves verification inconclusive.
                </.info>
              </p>
              <button
                class="btn btn-sm"
                disabled={@detail.comparison_options == []}
                phx-disable-with="Comparing…"
              >Record comparison</button>
            </.form>
            <div id="efficiency-comparisons" class="mt-4 space-y-3">
              <article
                :for={comparison <- @detail.comparisons}
                class="rounded-box border border-base-300 p-3 text-sm"
              >
                <strong>{state(comparison.state)}</strong><p>{comparison.reason}</p>
                <dl class="mt-2 grid grid-cols-2 gap-2 text-xs">
                  <div>
                    <dt>Stored bytes per request before</dt><dd>
                      {display(comparison.metrics["stored_bytes_per_request_before"])}
                    </dd>
                  </div>
                  <div>
                    <dt>Stored bytes per request after</dt><dd>
                      {display(comparison.metrics["stored_bytes_per_request_after"])}
                    </dd>
                  </div>
                  <div>
                    <dt>Task comparability</dt><dd>
                      {display(comparison.metrics["task_comparability"])}
                    </dd>
                  </div>
                  <div>
                    <dt>Outcome comparability</dt><dd>
                      {display(comparison.metrics["outcome_comparability"])}
                    </dd>
                  </div>
                </dl><p class="mt-1 text-xs text-base-content/60">
                  {stamp_at(comparison.inserted_at)}
                </p>
              </article>
            </div>
          </div>
        </.panel>
      </div>
      <.panel title="Review history" subtitle="Preserved across refreshes">
        <div id="efficiency-review-history" class="space-y-3 p-4">
          <p :if={@detail.reviews == []} class="text-sm text-base-content/60">No reviews recorded.</p>
          <article :for={review <- @detail.reviews} class="border-b border-base-300 pb-3 text-sm">
            <p class="font-medium">Revision {review.revision} · {state(review.status)}</p><p :if={
              review.rationale
            }>
              {review.rationale}
            </p><p :if={review.remediation_ref} class="break-words">
              Remediation: {review.remediation_ref}
            </p><p class="mt-1 text-xs text-base-content/60">{stamp_at(review.inserted_at)}</p>
          </article>
        </div>
      </.panel>
    </section>
    """
  end
end
