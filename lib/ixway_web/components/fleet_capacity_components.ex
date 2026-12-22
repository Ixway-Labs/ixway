defmodule IxwayWeb.FleetCapacityComponents do
  @moduledoc "Operator disclosures for passive engine observations and physical reservations."
  use IxwayWeb, :html
  alias IxwayWeb.Charts
  alias IxwayWeb.Configure.Search
  alias IxwayWeb.{DurationText, TimeText}

  attr :id, :string, required: true
  attr :capacity, :map, required: true
  attr :adapter, :string, default: nil
  attr :workload_scope, :string, default: "shared"

  @spec engine_observation(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def engine_observation(assigns) do
    snapshot = assigns.capacity[:snapshot] || %{}

    assigns =
      assign(assigns,
        snapshot: snapshot,
        adapter_name: snapshot[:adapter] || assigns.adapter || "configured engine",
        status_label: observation_status(assigns.capacity[:state]),
        explanation: observation_explanation(assigns.capacity[:state], snapshot[:error])
      )

    ~H"""
    <div id={@id} class="space-y-1 text-xs">
      <p class="font-medium">Engine observations: {@status_label}</p>
      <p class="text-base-content/65">{@explanation}</p>
      <div :if={@capacity[:snapshot]} class="space-y-1">
        <p>
          Adapter {@adapter_name} · observed {observed_ago(@capacity[:age_ms])}
          <span :if={@snapshot[:source]}>· poller {@snapshot[:source]}</span>
        </p>
        <p>
          Engine queued: {known(@snapshot[:queued_requests])} · running: {known(
            @snapshot[:running_requests]
          )}
        </p>
        <Charts.meter
          :if={@snapshot[:max_running_requests]}
          id={@id <> "-running"}
          value={@snapshot[:running_requests]}
          limit={@snapshot[:max_running_requests]}
          unit={:count}
          label="Engine requests"
          soft
          size={:compact}
        />
        <Charts.meter
          id={@id <> "-kv"}
          value={@snapshot[:kv_usage]}
          unit={:ratio}
          label="KV pressure"
          soft
          size={:compact}
        />
        <p :if={@snapshot[:token_capacity]}>
          Engine token capacity: {known(@snapshot[:token_capacity])}
        </p>
        <p :if={is_number(get_in(@snapshot, [:metadata, :kv_mean]))}>
          KV shows the hottest reported rank; rank mean: {pressure(
            get_in(@snapshot, [:metadata, :kv_mean])
          )}.
        </p>
        <p>Warm models: {warm_models(@snapshot[:warm_models])}</p>
      </div>
      <p class="text-base-content/65">
        <.info label="About passive engine readings">
          Passive engine readings are separate from gateway leases and hard reservations. Loaded weights do not prove a cached request prefix.
        </.info>
      </p>
      <p :if={@workload_scope == "gateway_only"} class="text-base-content/65">
        Gateway-only workload asserted.
        <.info label="About the gateway-only assertion">
          Operator asserts all inference work on this resource enters Ixway. Direct engine clients invalidate gateway-only work estimates.
        </.info>
      </p>
      <p
        :if={
          @workload_scope != "gateway_only" and @capacity[:state] == :fresh and
            (is_nil(@snapshot[:running_requests]) or is_nil(@snapshot[:queued_requests]))
        }
        class="text-base-content/65"
      >
        External work is unknown.
        <.info label="About unknown external work">
          Replica work estimates retain prior order until running and queued counts are known or exclusive Ixway traffic is declared.
        </.info>
      </p>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :runtime, :map, required: true

  @spec resource_reservation(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def resource_reservation(assigns) do
    ~H"""
    <div id={@id} class="space-y-1 text-xs">
      <p class="font-medium">
        Physical reservation: {if @runtime.dispatch_enabled, do: "configured", else: "not configured"}
      </p>
      <p class="break-all">Capacity key: {@runtime.resource_key}</p>
      <Charts.meter
        :if={@runtime.dispatch_enabled}
        id={@id <> "-meter"}
        value={@runtime.dispatch[:active]}
        limit={@runtime.dispatch[:local_limit] || :unknown}
        unit={:count}
        label={
          "Reserved on this gateway, " <>
            if(@runtime.dispatch[:dynamic], do: "reported grant", else: "allowance")
        }
        size={:compact}
      />
      <p :if={@runtime.dispatch_enabled}>
        {known(@runtime.queued)} waiting here. {if @runtime.dispatch[:scope] == :per_node,
          do: "Per-gateway ceiling",
          else: "Cluster resource ceiling"}: {known(@runtime.dispatch[:limit])}.
      </p>
      <p :if={@runtime.dispatch_enabled && @runtime.dispatch[:dynamic]}>
        Grant expiry: {DurationText.format(@runtime.dispatch[:grant_expires_in_ms])} remaining.
        <.info label="About grant expiry">
          Missing or expired grants have no known current allowance. A reported grant is usable only when its fence matches the current policy and has not expired.
        </.info>
      </p>
      <p :if={@runtime.dispatch_enabled} class="text-base-content/65">
        Queue limit: {@runtime.queue_limit} on this node.
        <.info label="About reservations">
          {reservation_explanation(@runtime.dispatch)} Endpoints sharing this key share these counts.
        </.info>
      </p>
      <p :if={!@runtime.dispatch_enabled} class="text-base-content/65">
        Declared concurrency and engine pressure are advisory. Configure Dispatch to enforce a capacity limit.
      </p>
      <.link navigate={Search.destination("routing.dispatch")} class="link">Configure backend capacity and waiting</.link>
    </div>
    """
  end

  defp observed_ago(age_ms) when is_number(age_ms) do
    now = DateTime.utc_now()
    TimeText.ago(DateTime.add(now, -round(age_ms), :millisecond), now)
  end

  defp observed_ago(_age_ms), do: "—"

  defp known(nil), do: "—"
  defp known(value) when is_number(value), do: delimit(value)
  defp known(value), do: to_string(value)
  defp pressure(value) when is_number(value), do: percent(value)
  defp pressure(_), do: "—"
  defp warm_models(nil), do: "—"
  defp warm_models([]), do: "none observed"
  defp warm_models(models), do: Enum.join(models, ", ")

  defp reservation_explanation(%{dynamic: true}),
    do: "Dynamic allowance requires a current fenced grant."

  defp reservation_explanation(%{scope: :per_node}),
    do:
      "Each gateway may admit this limit independently. Configure disjoint node_limits or dynamic grants for a cluster resource ceiling."

  defp reservation_explanation(_dispatch),
    do:
      "Explicit static node allowances must fit the cluster resource ceiling and remain consistent across gateways."

  defp observation_status(:poll_failed), do: "poll failed"
  defp observation_status(:revision_mismatch), do: "deployment or owner changed"
  defp observation_status(value), do: to_string(value || :unavailable)

  defp observation_explanation(:fresh, _),
    do: "Fresh reported fields may inform placement; absent fields remain unknown."

  defp observation_explanation(:disabled, _),
    do:
      "Polling is off or this deployment is disabled. Engine/provider queue depth is unavailable. Gateway accounting remains available separately."

  defp observation_explanation(:missing, _),
    do:
      "Waiting for a usable observation. Check passive polling configuration under Providers & Models."

  defp observation_explanation(:stale, _),
    do:
      "The observation expired and is not used for placement. Check engine reachability and the freshness limit."

  defp observation_explanation(:revision_mismatch, _),
    do: "The recorded deployment or poller changed. Placement waits for a current observation."

  defp observation_explanation(:poll_failed, error), do: poll_error(error)

  defp observation_explanation(_, _),
    do:
      "Observation cache unavailable. Engine/provider queue depth is unavailable; missing readings never mean idle."

  defp poll_error(:unauthorized),
    do: "Engine refused metadata authentication. Review the backend's stored credential."

  defp poll_error(:credentials_unavailable),
    do:
      "Background polling cannot resolve a stored credential. Client-passthrough authentication is unavailable off request."

  defp poll_error(:too_large),
    do: "Metadata exceeded the 1 MiB response limit. Use a smaller supported metadata endpoint."

  defp poll_error(:redirect),
    do:
      "Metadata endpoint redirected; polling does not follow redirects. Configure its final same-origin URL."

  defp poll_error(reason) when reason in [:timeout, :transport_error, :unavailable],
    do:
      "Metadata request could not complete. Check engine reachability and the observation timeout."

  defp poll_error(reason) when reason in [:invalid_response, :invalid_signal, :missing_signals],
    do:
      "Metadata does not match the adapter's supported fields. Check engine version, adapter and metrics configuration."

  defp poll_error(_),
    do:
      "Metadata polling failed. Check the configured same-origin endpoint, adapter and authentication; no failure body is retained."
end
