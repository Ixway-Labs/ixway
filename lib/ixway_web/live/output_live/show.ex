defmodule IxwayWeb.OutputLive.Show do
  @moduledoc """
  One durable output (ADR-0067 §7.4): the locator and — when
  `outputs.external_links` is on — its link out; kind,
  repository, branch and title; the evidence the parser kept; the
  producing turn with its label and the tool call that made it; the two
  spend figures, labelled; the attribution timeline; related outputs; the
  label's view of it; provenance and confidence; and the resolution
  literal, never a blank.

  Everything here is `Ixway.Observe.Outputs.Explorer`'s reading. Spend is
  turn cost and session cost through the turn's end, each with the
  requests it covers and how many were unpriced — two numbers, never a
  partition of the session across its outputs and never a ratio.
  """

  use IxwayWeb, :live_view

  alias Ixway.Observe.Outputs.Explorer
  alias Ixway.Query.Filter
  alias IxwayWeb.{AccessPolicy, Drill, Filters, Labeling, Terms, TimeText}

  @metadata_fields ~w(id kind confidence provenance session_id observed_at)a

  @impl true
  def mount(%{"id" => id} = params, _session, socket) do
    scope = socket.assigns.current_scope

    # Missing and refused leave by the same road with the same flash.
    with %{} = output <- Explorer.get(id),
         {:ok, %{content?: content?}} <- AccessPolicy.admit_detail(scope, {:output, output.id}) do
      {:ok,
       socket
       |> assign(:custody, {:output, output.id})
       |> assign(:content_disclosed?, content?)
       |> assign(:output, if(content?, do: output, else: Map.take(output, @metadata_fields)))
       |> assign(:via, Drill.origin(Filters.via(params), :outputs, scope))
       |> assign_detail(output, content?)}
    else
      _ ->
        {path, message} =
          AccessPolicy.detail_refusal(
            __MODULE__,
            scope,
            {~p"/outputs", "No output with id #{id}"}
          )

        {:ok, socket |> put_flash(:error, message) |> push_navigate(to: path)}
    end
  end

  # Without a content disclosure the locator, title and evidence (all read
  # from what was said) are not loaded; the page is the output's kind, how
  # sure the parser was, and where it sits.
  defp assign_detail(socket, output, false),
    do: assign(socket, :page_title, "Output #{String.slice(output.id, 0, 8)}")

  defp assign_detail(socket, output, true) do
    socket
    |> assign(:page_title, "Output · #{output.locator}")
    |> assign(:turn, Explorer.turn(output.turn_id))
    |> assign(:timeline, Explorer.timeline(output.id))
    |> assign(:costs, Explorer.costs(output))
    |> assign(:related, Explorer.related(output))
    |> assign(:products, Explorer.products(output.id))
    |> assign(:labeling, Labeling.state())
    |> assign(:ctx, %{via: socket.assigns.via})
    |> assign(:related_shown, 3)
  end

  @impl true
  def render(%{content_disclosed?: false} = assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:outputs}
      via={@via}
    >
      <div id="output-metadata" class="space-y-4">
        <.page_heading
          title={"#{Terms.output_kind(@output.kind)} output"}
          scope={TimeText.display(@output.observed_at, :second)}
          current_scope={@current_scope}
        >
          <:aside>
            <.chip id="output-kind" value={@output.kind}>{Terms.output_kind(@output.kind)}</.chip>
            <.confidence_badge id="output-confidence" confidence={@output.confidence} />
          </:aside>
        </.page_heading>

        <p id="content-not-disclosed" class="text-sm text-base-content/60">Content not disclosed</p>

        <.link
          :if={@output.session_id}
          id="output-session"
          navigate={Drill.to({:session, @output.session_id}, %{via: @via})}
          class="link link-hover text-sm"
        >
          Session
        </.link>
      </div>
    </Layouts.app>
    """
  end

  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:outputs}
      via={@via}
    >
      <.page_heading
        title={"#{Terms.output_kind(@output.kind)} · #{@output.locator}"}
        id="output-show"
        scope={scope_line(@output)}
        ask={%{page: "Output", output: @output.id}}
        current_scope={@current_scope}
      >
        <:info label="About this output">
          Everything here is the observation plane's reading of the session. Links out render only
          for http(s) locators, and only when outputs.external_links is on.
        </:info>
        <%!-- The header's three badges (R7): kind, how sure, how it was read. --%>
        <:aside>
          <.link id="output-kind" navigate={Drill.to({:outputs, kind_filter(@output.kind)}, @ctx)}>
            <.chip value={@output.kind}>{Terms.output_kind(@output.kind)}</.chip>
          </.link>
          <.confidence_badge
            id="output-confidence"
            confidence={@output.confidence}
            title={confidence_text(@output.confidence)}
          />
          <span
            id="output-provenance-value"
            class="badge badge-ghost badge-sm"
            title={provenance_text(@output.provenance)}
          >
            {@output.provenance}
          </span>
        </:aside>
      </.page_heading>

      <p :if={@output.title} id="output-title" class="text-sm">{@output.title}</p>
      <p :if={is_nil(@output.title)} id="output-untitled" class="text-sm text-base-content/60">
        untitled
        <.info label="Why untitled">
          No subject line was found and labeling has not titled it.
        </.info>
      </p>

      <div :if={@via} id="output-via" class="text-sm">
        <.link
          :if={Filters.nav_entry(@via)}
          navigate={Filters.nav_entry(@via).path}
          class="link link-hover"
        >
          ← {Filters.nav_entry(@via).label}
        </.link>
      </div>

      <div class="grid gap-4 lg:grid-cols-2">
        <.panel title="Location">
          <dl
            id="output-identity"
            class="grid grid-cols-[max-content_1fr] gap-x-4 gap-y-1 px-4 py-3 text-sm"
          >
            <dt class="text-base-content/60">Locator</dt>
            <dd class="flex items-center gap-2">
              <code
                id="output-locator"
                class="rounded bg-base-200 px-1 py-0.5 font-mono text-xs break-all"
              >
                {@output.locator}
              </code>
              <a
                :if={@output.href}
                id="output-external"
                href={@output.href}
                target="_blank"
                rel="noopener"
                class="link link-hover inline-flex items-center gap-1 text-xs"
              >
                <.icon name="hero-arrow-top-right-on-square" class="size-3" /> open
              </a>
              <span
                :if={is_nil(@output.href)}
                id="output-no-external"
                class="text-xs text-base-content/60"
                title="Links out render only for http(s) locators, and only when outputs.external_links is on"
              >
                quoted, not linked
              </span>
            </dd>
            <dt class="text-base-content/60">Repository</dt>
            <dd id="output-repository" class="font-mono text-xs">
              <.link
                :if={@output.repository}
                navigate={Drill.to({:outputs, repository_filter(@output.repository)}, @ctx)}
                class="link link-hover"
              >
                {@output.repository}
              </.link>
              <span :if={is_nil(@output.repository)} class="font-sans text-base-content/60">
                not resolved from the session
              </span>
            </dd>
            <dt class="text-base-content/60">Branch</dt>
            <dd id="output-branch" class="font-mono text-xs">{@output.branch || "—"}</dd>
          </dl>
        </.panel>

        <.panel title={"Properties · #{properties_count(@output)}"}>
          <details id="output-properties" class="px-4 py-3 text-sm">
            <summary class="cursor-pointer text-base-content/70">Show</summary>
            <dl class="mt-2 grid grid-cols-[max-content_1fr] gap-x-4 gap-y-1">
              <dt class="text-base-content/60">Locator kind</dt>
              <dd id="output-locator-kind" class="text-xs">{@output.locator_kind}</dd>
              <dt class="text-base-content/60">Workspace</dt>
              <dd id="output-workspace" class="font-mono text-xs">{@output.workspace || "—"}</dd>
              <dt class="text-base-content/60">{Terms.measure(:time)}</dt>
              <dd id="output-observed">
                <span :if={@output.observed_at}>{TimeText.display(@output.observed_at, :minute)}</span>
                <span :if={is_nil(@output.observed_at)}>—</span>
              </dd>
              <dt class="text-base-content/60">Key</dt>
              <dd id="output-key">{@output.key_name || "—"}</dd>
              <dt class="text-base-content/60">Resolution</dt>
              <dd id="output-resolution" class="text-base-content/70">
                {Explorer.resolution(@output)}
              </dd>
              <dt class="text-base-content/60">Evidence</dt>
              <dd id="output-evidence">
                <span :if={@output.evidence == %{}} class="text-base-content/60">
                  none kept
                  <.info label="Why no evidence">
                    Tier 2 free text is off, or the parser matched on the input alone.
                  </.info>
                </span>
                <dl
                  :if={@output.evidence != %{}}
                  class="grid grid-cols-[max-content_1fr] gap-x-3 text-xs"
                >
                  <%= for {key, value} <- Enum.sort(@output.evidence) do %>
                    <dt class="text-base-content/60">{key}</dt>
                    <dd id={"output-evidence-#{key}"} class="font-mono break-all">
                      {evidence_value(value)}
                    </dd>
                  <% end %>
                </dl>
              </dd>
            </dl>
          </details>
        </.panel>
      </div>

      <div class="grid gap-4 lg:grid-cols-2">
        <.panel title="Cost">
          <:info label="About the cost figures">
            Two labelled figures, never a share of the session per output. Turn cost is the
            requests serving the producing turn, exactly. Session cost runs to the end of that
            turn, inclusive.
          </:info>
          <div id="output-costs" class="grid gap-3 px-4 py-3 sm:grid-cols-2">
            <%!-- drill: none — two figures of one entity; the producing turn drills from the panel beside --%>
            <.stat id="output-turn-cost" label="Turn cost">
              <.money compact unit amount={@costs.turn.cost_usd} unpriced={@costs.turn.unpriced > 0} />
              <span class="block text-xs font-normal text-base-content/60">
                {@costs.turn.requests} {plural(@costs.turn.requests, "request")}<span :if={
                  @costs.turn.unpriced > 0
                }>, {@costs.turn.unpriced} unpriced</span>
              </span>
            </.stat>
            <.stat id="output-session-cost" label="Session cost to this turn">
              <.money
                compact
                amount={@costs.session_through.cost_usd}
                unpriced={@costs.session_through.unpriced > 0}
              />
              <span class="block text-xs font-normal text-base-content/60">
                {@costs.session_through.requests} {plural(@costs.session_through.requests, "request")}<span :if={
                  @costs.session_through.unpriced > 0
                }>, {@costs.session_through.unpriced} unpriced</span>
              </span>
            </.stat>
          </div>
        </.panel>

        <.panel title="Origin">
          <div id="output-turn" class="space-y-2 px-4 py-3 text-sm">
            <p :if={is_nil(@output.turn_id)} id="output-turn-missing" class="text-base-content/60">
              The producing turn was nilified by a re-derive; the session is still known.
            </p>
            <p :if={@output.turn_id}>
              <.link
                id="output-turn-drill"
                navigate={Drill.to({:session, @output.session_id, turn: @output.turn_id}, @ctx)}
                class="link link-hover"
              >
                Turn {@turn && @turn.seq} of session {String.slice(
                  @output.asserted_key || @output.session_id,
                  0,
                  12
                )}
              </.link>
              <span :if={@turn && @turn.summary} class="ml-1">
                <span class="text-base-content/30">✦</span> {@turn.summary}
                <span :if={@turn.activity} class="text-xs text-base-content/60">
                  {@turn.activity}
                </span>
              </span>
              <span :if={@turn && is_nil(@turn.summary)} class="ml-1 text-base-content/60">
                not yet labeled
              </span>
            </p>
            <p :if={@output.tool_call_id}>
              <.link
                id="output-call-drill"
                navigate={Drill.to({:session, @output.session_id, call: @output.tool_call_id}, @ctx)}
                class="link link-hover break-all font-mono text-xs"
              >
                tool call {@output.tool_use_id}
              </.link>
              <span class="text-xs text-base-content/60">on the flame tree</span>
            </p>
            <p>
              <.link
                id="output-session-drill"
                navigate={Drill.to({:session, @output.session_id}, @ctx)}
                class="link link-hover"
              >
                Open the session
              </.link>
            </p>
          </div>
        </.panel>
      </div>

      <div class={[
        "grid items-start gap-4",
        @related != [] && "lg:grid-cols-2"
      ]}>
        <.panel title="Timeline" subtitle="Observation order">
          <ol id="output-timeline" class="divide-y divide-base-300 text-sm">
            <li
              :for={step <- @timeline}
              id={"output-step-#{step.tool_use_id}-#{step.role}"}
              class="flex flex-wrap items-center gap-2 px-4 py-2"
            >
              <span class="badge badge-ghost badge-sm">{step.role}</span>
              <span class="min-w-0 break-all font-mono text-xs">{step.tool_name || "call"} {step.tool_use_id}</span>
              <span :if={step.seq} class="text-xs text-base-content/60">turn {step.seq}</span>
              <span :if={step.at} class="ml-auto font-mono text-xs text-base-content/60">{TimeText.display(
                step.at,
                :minute
              )}</span>
              <.drill
                id={"output-step-#{step.tool_use_id}-#{step.role}-drill"}
                href={
                  step.turn_id && Drill.to({:session, @output.session_id, turn: step.turn_id}, @ctx)
                }
                kind={:detail}
                label="Open this turn on its timeline"
              />
            </li>
          </ol>
        </.panel>

        <.panel
          :if={@related != []}
          title="Related outputs"
          subtitle="From the session"
        >
          <:info label="About related outputs">
            Read from the session, not from the repository.
          </:info>
          <div
            :for={group <- @related}
            id={"output-related-#{dom_slug(group.label)}"}
            class="border-t border-base-300 first:border-t-0"
          >
            <h3 class="px-4 pt-2 text-xs font-medium uppercase tracking-wide text-base-content/60">
              {group.label}
            </h3>
            <p :if={group.outputs == []} class="px-4 pb-2 text-sm text-base-content/60">none</p>
            <ul :if={group.outputs != []} class="divide-y divide-base-300 text-sm">
              <li
                :for={row <- Enum.take(group.outputs, @related_shown)}
                id={"output-related-#{row.id}"}
                class="flex flex-wrap items-center gap-2 px-4 py-1.5"
              >
                <.term value={row.kind} class="badge badge-ghost badge-xs" />
                <.link
                  navigate={Drill.to({:output, row.id}, @ctx)}
                  class="link link-hover break-all font-mono text-xs"
                >
                  {row.locator}
                </.link>
                <span :if={row.title} class="truncate text-base-content/70">{row.title}</span>
              </li>
            </ul>
            <details :if={length(group.outputs) > @related_shown} class="px-4 pb-2 text-sm">
              <summary class="cursor-pointer text-base-content/60">
                +{length(group.outputs) - @related_shown} more
              </summary>
              <ul class="divide-y divide-base-300">
                <li
                  :for={row <- Enum.drop(group.outputs, @related_shown)}
                  id={"output-related-#{row.id}"}
                  class="flex flex-wrap items-center gap-2 py-1.5"
                >
                  <.term value={row.kind} class="badge badge-ghost badge-xs" />
                  <.link
                    navigate={Drill.to({:output, row.id}, @ctx)}
                    class="link link-hover break-all font-mono text-xs"
                  >
                    {row.locator}
                  </.link>
                  <span :if={row.title} class="truncate text-base-content/70">{row.title}</span>
                </li>
              </ul>
            </details>
          </div>
        </.panel>
      </div>

      <.panel title="The label's view" subtitle="Linked by the labeler">
        <%!-- drill: none — label rows of this one output; the output is the page --%>
        <table id="output-products" class="table table-sm">
          <tbody>
            <tr :if={@products == []}>
              <td class="text-sm text-base-content/60">
                <Labeling.notice
                  reader={IxwayWeb.AccessPolicy.link_admission(@current_scope)}
                  id="output-products-empty"
                  topic={:outputs_pending}
                  state={@labeling}
                  variant="plain"
                  lead={if @labeling == :off, do: "No work product points here."}
                />
              </td>
            </tr>
            <tr :for={product <- @products} id={"output-product-#{product.id}"}>
              <td>
                <.term
                  axis={:work_product_kind}
                  value={product.kind}
                  class="badge badge-ghost badge-sm"
                />
              </td>
              <td>{product.title || "untitled"}</td>
              <td class="text-xs text-base-content/60">{product.source}</td>
            </tr>
          </tbody>
        </table>
      </.panel>
    </Layouts.app>
    """
  end

  defp scope_line(output) do
    case TimeText.display(output.observed_at, :minute) do
      {:safe, time} -> {:safe, ["observed ", time]}
      text -> "observed #{text}"
    end
  end

  # The facts the Properties disclosure holds that have a value.
  defp properties_count(output) do
    [output.locator_kind, output.workspace, output.observed_at, output.key_name]
    |> Enum.count(& &1)
    |> Kernel.+(if output.evidence == %{}, do: 1, else: 1 + map_size(output.evidence))
  end

  defp kind_filter(kind), do: Filter.put(Filter.new(:outputs), {:kind, :eq, kind})

  defp repository_filter(repository),
    do: Filter.put(Filter.new(:outputs), {:repository, :eq, repository})

  defp provenance_text("result"), do: "parsed from the tool result"
  defp provenance_text("input"), do: "parsed from the tool input alone"
  defp provenance_text("client"), do: "reported by the client"
  defp provenance_text("llm"), do: "the title is the labeler's; the locator is not"
  defp provenance_text("resolved"), do: "enriched by a credentialed resolver"
  defp provenance_text(other), do: other

  defp confidence_text("exact"), do: "the locator was read from the producer's own result"
  defp confidence_text("inferred"), do: "read from the input or a neighbouring line"
  defp confidence_text("reported"), do: "a client said so"
  defp confidence_text(other), do: other

  defp evidence_value(value) when is_binary(value), do: value
  defp evidence_value(value) when is_list(value), do: Enum.join(value, ", ")
  defp evidence_value(value), do: inspect(value)

  defp plural(1, noun), do: noun
  defp plural(_count, noun), do: noun <> "s"
end
