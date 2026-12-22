defmodule IxwayWeb.TrafficLive.Display do
  @moduledoc "Formatting shared by the gateway destination map and its detail view."

  alias IxwayWeb.{DashboardMetrics, DurationText, Metric}

  @doc "Names the membership scope of a subscription pool."
  @spec pool_scope_label(scope :: String.t()) :: String.t()
  def pool_scope_label("user"), do: "Personal pool"
  def pool_scope_label("team"), do: "Team pool"
  def pool_scope_label("organization"), do: "Organization pool"

  # Subscription sources report the share REMAINING (0–100); every quota on
  # this page is shown as used (100 − remaining). Unknown stays nil, never 0.
  @doc "Converts a reported remaining percentage into usage while preserving unknown quota."
  @spec quota_used(remaining :: number() | nil) :: number() | nil
  def quota_used(nil), do: nil
  def quota_used(remaining) when is_number(remaining), do: 100 - remaining

  @doc "Labels quota as the share consumed, or a dash for an unknown share."
  @spec quota_used_text(remaining :: number() | nil) :: String.t()
  def quota_used_text(remaining) do
    case quota_used(remaining) do
      nil -> "—"
      used -> DashboardMetrics.percent(used / 100) <> " used"
    end
  end

  @doc "Formats a settlement count only when the traffic sample is present."
  @spec settled_count(traffic :: map() | nil) :: String.t()
  def settled_count(nil), do: "—"
  def settled_count(%{count: count}), do: Metric.delimit(count)

  @doc "Groups known counts and renders a dash for missing counters."
  @spec count(value :: number() | nil) :: String.t()
  def count(nil), do: "—"
  def count(value), do: Metric.delimit(value)

  @doc "Formats measured latency through the shared duration rule."
  @spec latency(ms :: number() | nil) :: String.t()
  def latency(ms), do: DurationText.format(ms)
end
