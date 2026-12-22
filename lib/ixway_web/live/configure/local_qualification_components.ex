defmodule IxwayWeb.Configure.LocalQualificationComponents do
  @moduledoc "Local workflow facts and typed, reviewed commands inside Model specs."
  use IxwayWeb, :html
  alias IxwayWeb.{Configure, Controls}
  attr :row, :map, required: true
  attr :forms, :map, default: %{}
  attr :target, :any, default: nil

  @spec workflow(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def workflow(assigns) do
    development = run_options(assigns.row, "development")
    confirmation = run_options(assigns.row, "confirmation")

    assigns =
      assign(assigns,
        development: development,
        confirmation: confirmation,
        split: if(development == [], do: "development", else: "confirmation"),
        pair_ready: development != [] and confirmation != [],
        origin: gateway_origin(),
        next_step: next_step(assigns.row, development, confirmation)
      )

    ~H"""
    <div :if={@row.local_workflow} id="local-workflow" class="space-y-4 text-xs">
      <p id="local-workflow-next" class="font-medium">Next: {@next_step}</p>
      <details id="local-resource-status">
        <summary class="cursor-pointer text-muted">Resource status and coverage</summary>
        <.fact_list class="mt-2">
          <:item label="Resource">
            <span class="break-all">{@row.local_workflow.resource_key}</span>
          </:item>
          <:item label="Snapshot">{@row.local_workflow.sampled_at}</:item>
          <:item label="Coverage">{@row.local_workflow.coverage}</:item>
        </.fact_list>
        <.info
          :if={match?({:ok, _}, @row.local_workflow.work_summary)}
          label="Scope of resource counts"
        >
          Permit counts are complete only for this single-owner reservation. Device utilization,
          remaining work and peer work are unknown; engine telemetry is separate.
        </.info>
        <div :for={hold <- @row.local_workflow.holds} class="mt-2">
          <.fact_list>
            <:item label="Engine work">{hold.state}</:item>
            <:item label="Generation">{hold.generation}</:item>
          </.fact_list>
          <p class="mt-1">
            Uncertain work needs owner fencing; waiting or restoring settings does not release it.
          </p>
        </div>
      </details>
      <p :if={!@row.local_workflow.protected}>Attach/observe only.</p>
      <.info :if={!@row.local_workflow.protected} label="Requirements for local qualification">
        Edit this provider: Custom endpoint, OpenAI Chat, no authentication, one model, Local
        location, a shared resource group, then Local trials: Protected serial trials. This
        closes inference until custody is reviewed. A shared engine stays observe-only.
      </.info>
      <details :if={@row.local_workflow.protected}>
        <summary class="cursor-pointer">1. Review resource custody</summary>
        <.form
          :let={form}
          for={@forms["resource"] || %{}}
          as={:local}
          id="local-resource-form"
          phx-submit="stage_local_resource"
          phx-change={JS.push("local_form_changed", target: @target, value: %{kind: "resource"})}
          class="space-y-2"
        >
          <input type="hidden" name="local[backend]" value={@row.backend} />
          <p>Review only after fencing every gateway and direct client.</p>
          <.info label="Resource reservation limits and fencing">
            Proceed only if you control every gateway and direct client. This does not fence or
            restart any engine; a shared or uncertain engine stays closed.
            <.fact_list class="mt-1">
              <:item label="Requests">1</:item>
              <:item label="Input">4,096 bytes</:item>
              <:item label="Output">256 tokens</:item>
              <:item label="Context">4,096 tokens</:item>
              <:item label="Template reserve">512 tokens</:item>
            </.fact_list>
          </.info>
          <.input
            field={form[:gateway_fence_ref]}
            label="Evidence that other gateways are fenced"
            required
          />
          <.input
            field={form[:engine_fence_ref]}
            label="Evidence that direct clients and prior engine work are fenced"
            required
          />
          <.input
            field={form[:proof_ref]}
            label="Exclusive-resource ownership evidence reference"
            required
          />
          <.input
            field={form[:fence_confirmed]}
            type="checkbox"
            label="I have completed fencing and accept the immutable serial deployment limits"
          />
          <button type="submit" class="btn btn-outline btn-sm">Review resource reservation</button>
        </.form>
        <button
          :if={@row.local_workflow.resource}
          type="button"
          phx-click="stage_local_close"
          phx-value-backend={@row.backend}
          class="btn btn-outline btn-sm mt-2"
        >Review closing admission</button>
      </details>
      <details :if={
        @row.local_deployment && @row.local_deployment.reviewed_at && @row.local_workflow.admitted
      }>
        <summary class="cursor-pointer">2. Run development and confirmation</summary>
        <.form
          :let={form}
          for={@forms["trial"] || %{"split" => @split, "origin" => @origin}}
          as={:local}
          id="local-trial-form"
          phx-submit="stage_local_trial"
          phx-change={JS.push("local_form_changed", target: @target, value: %{kind: "trial"})}
          class="space-y-2"
        >
          <input type="hidden" name="local[deployment]" value={@row.local_deployment.id} />
          <p>Two tasks; four sends; four minutes. Local only.</p>
          <.info label="Trial budget and independent checks">
            Two isolated read-file tasks, at most four sends of 256 output tokens, 120 seconds per
            task. Independent JSON checks; no paid judge or rescue. Confirmation uses different
            files and sessions. Does not qualify arbitrary agent tasks.
          </.info>
          <span id="local-split-label" class="label">Trial split</span>
          <Controls.segmented
            id="local-split"
            name={form[:split].name}
            value={form[:split].value}
            aria-labelledby="local-split-label"
            options={[{"Development", "development"}, {"Independent confirmation", "confirmation"}]}
          />
          <.input
            field={form[:assurance_ref]}
            label="Immutable deployment assertion reference"
            required
          />
          <.input
            field={form[:origin]}
            label="Gateway address on this server"
            type="url"
            required
          />
          <.input
            field={form[:retain_artifacts]}
            type="checkbox"
            label="Retain trial prompts, tool results and independent artifacts"
          />
          <button type="submit" class="btn btn-outline btn-sm">Review and start trial</button>
        </.form>
      </details>
      <details :if={@row.local_workflow.runs != []} id="local-trial-history">
        <summary class="cursor-pointer">Trial history · {length(@row.local_workflow.runs)}</summary>
        <div :for={run <- @row.local_workflow.runs} class="space-y-1 border-t border-base-300 pt-2">
          <p>{run.payload["split"]}: {run.state} · {run.id} · expires {run.expires_at}</p>
          <% econ = @row.local_workflow.economics[run.id] %>
          <.fact_list>
            <:item label="Passed tasks" hint="reported">
              {econ.reported_passed_tasks}/{econ.offered_tasks}
            </:item>
            <:item label="Known cost">{IxwayWeb.Metric.money(econ.known_subtotal_usd)}</:item>
            <:item label="Unknown or UNPRICED">
              {IxwayWeb.Metric.delimit(econ.unknown_or_unpriced_requests)} requests
            </:item>
            <:item label="Total">{IxwayWeb.Metric.money(econ.total_usd)}</:item>
          </.fact_list>
          <p class="text-muted">
            Outcomes are historical; invoice and per-attempt costs are not reconciled.
          </p>
          <p :if={run.state in ["proposed", "approved", "running"]}>
            Expired plans cannot send work; an interrupted run is incomplete evidence.
          </p>
          <p :for={{case_id, result} <- run.outcomes["cases"] || %{}}>
            {case_id}: {result["state"]} · {IxwayWeb.DurationText.format(result["latency_ms"])}
          </p>
          <button
            :if={run.state in ["proposed", "approved", "running"]}
            phx-click="stage_local_cancel"
            phx-value-id={run.id}
            class="btn btn-ghost btn-xs"
          >Review cancelling trial</button>
        </div>
      </details>
      <details :if={@row.local_workflow.admitted and @pair_ready} id="local-grant">
        <summary class="cursor-pointer">3. Grant the checked workflow</summary>
        <.form
          :let={form}
          for={@forms["grant"] || %{}}
          as={:local}
          id="local-grant-form"
          phx-submit="stage_local_grant"
          phx-change={JS.push("local_form_changed", target: @target, value: %{kind: "grant"})}
          class="space-y-2"
        >
          <Controls.field_picker
            field={form[:development]}
            label="Completed development run"
            prompt="Choose development evidence"
            options={@development}
            required
          />
          <Controls.field_picker
            field={form[:confirmation]}
            label="Completed confirmation run"
            prompt="Choose independent confirmation"
            options={@confirmation}
            required
          />
          <Controls.field_picker
            field={form[:key]}
            label="Local workflow key"
            prompt="Choose a local workflow key"
            options={Enum.map(@row.local_workflow.keys, &{&1.name, &1.id})}
            disabled={@row.local_workflow.keys == []}
            required
          />
          <Controls.field_picker
            field={form[:entrypoint]}
            label="Current routing profile"
            prompt="Choose a routing profile"
            options={@row.local_workflow.profiles}
            disabled={@row.local_workflow.profiles == []}
            required
          />
          <.link
            navigate={Configure.tab_path("access", "credentials", keys: "qualified", credential: "qualified") <> "#mint-key"}
            class="link"
          >Create a local workflow key in Access</.link>
          <.link
            :if={@row.local_workflow.profiles == []}
            navigate={Configure.tab_path("routing", "profiles")}
            class="link"
          >Add a routing profile</.link>
          <.info label="Task grant scope and expiry">
            Evidence is rechecked when you save. The grant is local-only, at most five minutes,
            and supports quality/latency checks with UNPRICED costs. It establishes no cash savings.
          </.info>
          <p
            :if={@row.local_workflow.keys == [] or @row.local_workflow.profiles == []}
            id="local-grant-blocked"
          >
            Create a local workflow key and a routing profile before granting access.
          </p>
          <button
            type="submit"
            disabled={@row.local_workflow.keys == [] or @row.local_workflow.profiles == []}
            class="btn btn-outline btn-sm"
          >Review task grant</button>
        </.form>
      </details>
      <details
        :if={@row.local_workflow.grants != [] or @row.local_workflow.requests != []}
        id="local-request-history"
      >
        <summary class="cursor-pointer">Grants and request receipts</summary>
        <p :for={grant <- @row.local_workflow.grants}>
          Grant {grant.id}: {if grant.withdrawn_at,
            do: "Withdrawn",
            else: "Expires #{grant.expires_at}"}. Resource generation {grant.resource_generation}; current admission is independently checked.
        </p>
        <div class="flex flex-wrap gap-2">
          <.link
            :for={id <- @row.local_workflow.requests}
            navigate={IxwayWeb.Drill.to({:request, id}, %{via: :cfg_providers})}
            class="link"
          >Request {id}</.link>
        </div>
        <.info label="Limits of replay">
          Replay cannot reconstruct historical engine queues, ownership or uncertain work. Use actual request receipts; no simulated success is shown for those unknowns.
        </.info>
      </details>
    </div>
    """
  end

  defp run_options(%{local_workflow: nil}, _split), do: []

  defp run_options(row, split) do
    row.local_workflow.runs
    |> Enum.filter(fn run ->
      cases = Map.values(run.outcomes["cases"] || %{})

      run.payload["split"] == split and run.state == "completed" and
        length(cases) == 2 and Enum.all?(cases, &(&1["state"] == "passed")) and
        run.resource_generation ==
          (row.local_workflow.resource && row.local_workflow.resource.generation) and
        is_struct(run.completed_at, DateTime) and
        DateTime.diff(DateTime.utc_now(), run.completed_at, :second) in 0..86_400
    end)
    |> Enum.map(&{"#{split} · #{&1.completed_at} · #{&1.id}", &1.id})
  end

  defp next_step(%{local_workflow: nil}, _, _), do: "Refresh Model specs for current status."

  defp next_step(%{local_workflow: %{protected: false}}, _, _),
    do: "Inspect metadata, or keep ordinary local routing."

  defp next_step(%{local_workflow: %{admitted: false}}, _, _),
    do: "Review exclusive resource custody; shared engines stay closed."

  defp next_step(%{local_deployment: nil}, _, _), do: "Inspect and review the deployment."

  defp next_step(%{local_deployment: %{reviewed_at: nil}}, _, _),
    do: "Review the deployment observation."

  defp next_step(_, [], _), do: "Run development with independent checks."
  defp next_step(_, _, []), do: "Run independent confirmation."
  defp next_step(_, _, _), do: "Choose the passing run pair and review a finite task grant."

  defp gateway_origin do
    case IxwayWeb.Endpoint.server_info(:http) do
      {:ok, {address, port}} when address in [{0, 0, 0, 0}, {127, 0, 0, 1}] ->
        "http://127.0.0.1:#{port}"

      {:ok, {address, port}}
      when address in [{0, 0, 0, 0, 0, 0, 0, 0}, {0, 0, 0, 0, 0, 0, 0, 1}] ->
        "http://[::1]:#{port}"

      _ ->
        ""
    end
  rescue
    _ -> ""
  end
end
