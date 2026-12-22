defmodule Ixway.Operator.SettingUnits do
  @moduledoc """
  The units a duration or byte-size setting is shown in, and the words for
  them. The Configure controls (`IxwayWeb.Controls`) and the core review text
  (`Ixway.Operator.SettingPresentation.value_text/2`) both read these, so a
  page and a control-MCP plan state a value the same way.
  """

  @duration_ms %{ms: 1, s: 1_000, min: 60_000, h: 3_600_000, d: 86_400_000}
  @bytes %{b: 1, kib: 1_024, mib: 1_048_576, gib: 1_073_741_824}
  @byte_units [:b, :kib, :mib, :gib]
  @unit_labels %{
    ms: "ms",
    s: "seconds",
    min: "minutes",
    h: "hours",
    d: "days",
    b: "bytes",
    kib: "KiB",
    mib: "MiB",
    gib: "GiB"
  }

  @doc "Milliseconds in each duration unit."
  @spec duration_factors() :: %{atom() => pos_integer()}
  def duration_factors, do: @duration_ms

  @doc "Bytes in each size unit."
  @spec byte_factors() :: %{atom() => pos_integer()}
  def byte_factors, do: @bytes

  @doc "The size units, smallest first."
  @spec byte_units() :: [atom()]
  def byte_units, do: @byte_units

  @doc "A unit as a reader names it (`:min` → `\"minutes\"`)."
  @spec unit_label(unit :: atom()) :: String.t()
  def unit_label(unit), do: Map.fetch!(@unit_labels, unit)

  @doc """
  The amount and unit a duration or size shows a stored value in: the
  largest offered unit that states it exactly.
  """
  @spec display(control :: map(), value :: term()) :: {String.t(), atom()}
  def display(%{control: :duration} = control, value),
    do: shown(value, @duration_ms, control.units, control.base)

  def display(%{control: :bytes}, value), do: shown(value, @bytes, @byte_units, :b)

  defp shown(value, factors, units, base) when is_integer(value) and value > 0 do
    total = value * Map.fetch!(factors, base)

    unit =
      units
      |> Enum.sort_by(&Map.fetch!(factors, &1), :desc)
      |> Enum.find(base, &(rem(total, Map.fetch!(factors, &1)) == 0))

    {Integer.to_string(div(total, Map.fetch!(factors, unit))), unit}
  end

  defp shown(value, _factors, _units, base) when is_integer(value),
    do: {Integer.to_string(value), base}

  defp shown(_unset, _factors, _units, base), do: {"", base}
end
