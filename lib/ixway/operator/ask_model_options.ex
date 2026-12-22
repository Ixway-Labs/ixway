defmodule Ixway.Operator.AskModelOptions do
  @moduledoc """
  Render-time `<select>` options for `ask.model` (`IxwayWeb.Configure.SettingRow`).

  The gateway's model catalogue is runtime data — backends and their served
  models can change between one page load and the next — so options are
  resolved fresh on every call rather than baked into the settings registry.
  `resolve/1` never raises: a catalogue that is empty, or a registry that is
  not yet warm, still yields the off option and the current stored value (if
  any), because a broken dropdown must never block reading or clearing
  `ask.model`.

  Each catalogue option is labeled with the backend(s) that serve it and,
  only when `Ixway.Gateway.Capability` holds a positive descriptor for at
  least one of them, whether tools are supported — capability silence is
  "unknown", not "no", and is not asserted here as a badge either way.
  """

  alias Ixway.Gateway.{Capability, ModelCatalog}

  @off_label "— off —"

  @doc "Options for the select, as `{label, value}` pairs. `current` stays selectable even if stale."
  @spec resolve(current :: String.t() | nil) :: [{String.t(), String.t()}]
  def resolve(current) do
    catalogue_options = catalogue_options()
    known = MapSet.new(catalogue_options, fn {_label, value} -> value end)

    [{@off_label, ""} | catalogue_options] ++ stale_option(current, known)
  end

  defp catalogue_options do
    ModelCatalog.models_by_backend()
    |> Enum.sort_by(fn {model, _backend_ids} -> model end)
    |> Enum.map(fn {model, backend_ids} -> {label(model, backend_ids), model} end)
  rescue
    _error -> []
  end

  defp stale_option(current, _known) when current in [nil, ""], do: []

  defp stale_option(current, known) do
    if MapSet.member?(known, current),
      do: [],
      else: [{"#{current} (not in catalogue)", current}]
  end

  defp label(model, backend_ids) do
    base = "#{model} · #{Enum.join(backend_ids, ", ")}"
    if any_tools?(model, backend_ids), do: base <> " · tools", else: base
  end

  defp any_tools?(model, backend_ids) do
    Enum.any?(backend_ids, fn backend_id ->
      case Capability.describe(backend_id, model) do
        %{provenance: :unknown} -> false
        %{capabilities: capabilities} -> MapSet.member?(capabilities, :tools)
      end
    end)
  end
end
