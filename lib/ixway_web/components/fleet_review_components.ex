defmodule IxwayWeb.FleetReviewComponents do
  @moduledoc "Explicit review workflows for deployment measurements and external model quality."
  use IxwayWeb, :html

  alias IxwayWeb.TimeText

  attr :calibration_form, :any, required: true
  attr :calibration_review, :any, default: nil
  attr :calibration_error, :string, default: nil
  attr :performance_form, :any, required: true
  attr :performance_review, :any, default: nil
  attr :performance_error, :string, default: nil
  attr :targets, :list, required: true
  attr :target, :any, required: true

  @spec fleet_review_panel(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def fleet_review_panel(assigns) do
    ~H"""
    <div id="fleet-evidence-workflows" class="grid gap-4 lg:grid-cols-2">
      <details
        id="fleet-calibration"
        open={
          !is_nil(@calibration_review) or !is_nil(@calibration_error) or
            @calibration_form[:target].value not in [nil, ""] or
            @calibration_form[:document].value not in [nil, ""]
        }
        class="rounded-box border border-base-300 bg-base-100 p-5"
      >
        <summary class="cursor-pointer font-semibold">Calibrate a GPU deployment</summary>
        <p class="mt-3 text-sm text-base-content/70">
          Prepare an import template, then add completed engine measurements.
          <.info label="About calibration">
            Declare the resource and replica groups, deployment revision, weights, quantization and context first. Prepare an import template,
            then add completed engine measurements across short/long prompts, short/long outputs,
            serial/concurrent work and cold/warm weights. Ixway makes no inference request here.
          </.info>
        </p>
        <.form
          for={@calibration_form}
          id="fleet-calibration-form"
          phx-change="edit_calibration"
          phx-submit="review_calibration"
          phx-target={@target}
          class="mt-4 space-y-3"
        >
          <Controls.field_picker
            field={@calibration_form[:target]}
            label="Deployment"
            prompt="Choose a deployment"
            options={@targets}
          />
          <button
            type="button"
            phx-click="prepare_calibration"
            phx-target={@target}
            class="btn btn-sm btn-outline"
          >Prepare import template</button>
          <.input
            field={@calibration_form[:document]}
            type="textarea"
            label="Measurement JSON"
            rows="8"
            maxlength="1048576"
          />
          <p class="text-xs text-base-content/65">
            At most 2,048 samples / 1 MiB.
            <.info label="About measurement JSON">
              Use actual token counts and engine prefill/decode durations; client TTFT cannot measure
              prefill alone. Review never saves or changes placement mode.
            </.info>
          </p>
          <.button variant="primary">Review measurements</.button>
        </.form>
        <p
          :if={@calibration_error}
          id="fleet-calibration-error"
          role="alert"
          class="mt-3 text-sm text-error"
        >
          {@calibration_error}
        </p>
        <div
          :if={@calibration_review}
          id="fleet-calibration-review"
          class="mt-4 space-y-3 text-sm"
          role="status"
        >
          <% proposal = @calibration_review.proposal %>
          <% evidence = proposal["profile"]["calibration"] %>
          <p class="font-medium">
            {proposal["identity"]["backend_id"]} / {proposal["identity"]["model"]}
          </p>
          <dl class="grid grid-cols-2 gap-2">
            <dt>Reported samples</dt><dd>{evidence["sample_count"]}</dd>
            <dt>Prefill estimate</dt><dd>
              {IxwayWeb.Metric.throughput(proposal["profile"]["prefill_tps"])}
            </dd>
            <dt>Decode estimate</dt><dd>
              {IxwayWeb.Metric.throughput(proposal["profile"]["decode_tps"])}
            </dd>
            <dt>Cold load estimate</dt><dd>
              {IxwayWeb.DurationText.format(proposal["profile"]["load_ms"])}
            </dd>
            <dt>Evidence expires</dt><dd class="break-all">{stamp(evidence["expires_at"])}</dd>
          </dl>
          <p>
            These summaries describe operator-reported engine measurements. They are estimates, with no latency guarantee.
          </p>
          <ul :if={proposal["warnings"] != []} class="list-inside list-disc text-warning">
            <li :for={warning <- proposal["warnings"]}>{warning_message(warning)}</li>
          </ul>
          <p :if={proposal["warnings"] != []}>
            You can save this evidence; placement retains declared order until coverage is complete.
          </p>
          <details>
            <summary class="cursor-pointer link">Sample coverage</summary>
            <ul class="mt-2 font-mono text-xs">
              <li :for={{stratum, count} <- Enum.sort(evidence["coverage"])}>{stratum}: {count}</li>
            </ul>
          </details>
          <button
            type="button"
            id="save-fleet-calibration"
            phx-click="save_calibration"
            phx-target={@target}
            class="btn btn-primary btn-sm"
          >Save reviewed calibration</button>
        </div>
        <.link
          href={Ixway.Docs.url("local-inference#calibrate-a-deployment")}
          class="link mt-4 inline-block text-xs"
        >
          Measurement format and qualification guidance
        </.link>
      </details>
      <details
        id="model-performance-import"
        open={
          !is_nil(@performance_review) or !is_nil(@performance_error) or
            @performance_form[:document].value not in [nil, ""]
        }
        class="rounded-box border border-base-300 bg-base-100 p-5"
      >
        <summary class="cursor-pointer font-semibold">Review external model performance</summary>
        <p class="mt-3 text-sm text-base-content/70">
          Import tier proposals from a performance-clustering system.
          <.info label="About external performance">
            Import Frontier, Standard and Light proposals from a performance-clustering system.
            Review the target bindings and quality changes before saving. GPU throughput never assigns quality.
          </.info>
        </p>
        <.form
          for={@performance_form}
          id="model-performance-form"
          phx-change="edit_performance"
          phx-submit="review_performance"
          phx-target={@target}
          class="mt-4 space-y-3"
        >
          <.input
            field={@performance_form[:document]}
            type="textarea"
            label="Performance manifest JSON"
            rows="8"
            maxlength="1048576"
          />
          <p class="text-xs text-base-content/65">
            Manifest version 1.
            <.info label="About the manifest">
              Version 1 binds a generation, evaluation/expiry, evidence source, model revisions,
              tiers, confidence and named axes to existing approved targets. No sidecar is required.
            </.info>
          </p>
          <.button variant="primary">Review model proposals</.button>
        </.form>
        <p
          :if={@performance_error}
          id="model-performance-error"
          role="alert"
          class="mt-3 text-sm text-error"
        >
          {@performance_error}
        </p>
        <div :if={@performance_review} id="model-performance-review" class="mt-4 space-y-3 text-sm">
          <% proposal = @performance_review.proposal %>
          <p>{length(proposal["models"])} target bindings · generation {proposal["generation"]}</p>
          <p class="break-all">Evidence source: {proposal["source_ref"]}</p>
          <p>Evaluated {stamp(proposal["evaluated_at"])} · expires {stamp(proposal["expires_at"])}</p>
          <ul class="max-h-96 space-y-3 overflow-auto rounded-box border border-base-300 p-3">
            <li :for={row <- proposal["models"]}>
              <span class="font-medium">{row["backend"]} / {row["model"]}</span>: {row[
                "previous_class"
              ] || "unclassified"} → {row["class"]}
              <span class="block text-xs text-base-content/65">{row["evidence"]["id"]} · revision {row[
                "evidence"
              ]["revision"]} · reported confidence {row["evidence"]["confidence"]}</span>
              <details class="mt-1 text-xs">
                <summary class="cursor-pointer link">Reported performance axes</summary>
                <ul class="mt-1 space-y-1">
                  <li :for={axis <- row["evidence"]["axes"]}>
                    {axis["name"]}: {axis["value"]} {axis["unit"]} · confidence {axis["confidence"]}
                  </li>
                </ul>
              </details>
              <span :if={!row["revision_verified"]} class="block text-warning">
                Deployment revision is not verified. Review the upstream model identity before saving.
              </span>
            </li>
          </ul>
          <p>
            Saving updates quality declarations only.
            <.info label="About saving quality declarations">
              Saving updates operator quality declarations and keeps capabilities. Routes, residency, pins and key budgets still apply.
              Approved target bindings do not add targets to routing profiles. Evidence expiry does not automatically remove your saved declaration.
            </.info>
          </p>
          <button
            type="button"
            id="save-model-performance"
            phx-click="save_performance"
            phx-target={@target}
            class="btn btn-primary btn-sm"
          >Save reviewed quality declarations</button>
        </div>
        <.link
          href={Ixway.Docs.url("local-inference#external-model-performance-contract")}
          class="link mt-4 inline-block text-xs"
        >
          Public manifest format
        </.link>
      </details>
    </div>
    """
  end

  defp warning_message("incomplete_strata"),
    do: "Some prompt/output, concurrency or cold/warm strata have fewer than three measurements."

  defp warning_message("small_sample"), do: "Fewer than 50 completed samples were supplied."
  defp warning_message("cold_load_unmeasured"), do: "Cold model loading was not measured."

  # A stored ISO 8601 instant in the reader's zone; `—` when absent or unreadable.
  defp stamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> TimeText.display(at, :minute)
      _ -> "—"
    end
  end

  defp stamp(_value), do: "—"
end
