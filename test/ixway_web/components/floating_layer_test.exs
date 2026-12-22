defmodule IxwayWeb.FloatingLayerTest do
  @moduledoc """
  Nothing that floats over the page may be drawn inside the element it
  describes. Panels clip their corners and tables scroll sideways, so a popup
  positioned inside either was cut off at its edge; `assets/js/popovers.js`
  now owns every floating surface (the (i), the row menu, the `data-tip` hover
  tip, and `<details class="dropdown">` menus) and keeps each out of reach of
  any ancestor's overflow. These read the component sources, because the
  failure is a mechanism coming back, not one component's markup.
  """

  use ExUnit.Case, async: true

  @sources Path.wildcard("lib/ixway_web/**/*.{ex,heex}")

  # daisyUI's tooltip is a CSS pseudo-element inside the element: exactly the
  # clipped kind. `role="tooltip"` on a top-layer readout is fine.
  @daisy_tooltip ~r/(?<!role=)"tooltip[ "]|\btooltip-(?:delayed|bottom|top|left|right|open|content)\b/

  test "no component uses daisyUI's clipped CSS tooltip; data-tip is the shared top-layer tip" do
    offenders =
      for path <- @sources,
          {line, n} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          Regex.match?(@daisy_tooltip, line),
          do: "#{path}:#{n}: #{String.trim(line)}"

    assert offenders == []
  end

  # `floatDropdown` pins a dropdown's content when its `<details>` toggles
  # open. A focus-driven daisyUI dropdown (a span or div) never toggles, so it
  # would stay absolutely positioned and clipped.
  test "every daisyUI dropdown is a <details>, which popovers.js pins while open" do
    offenders =
      for path <- @sources,
          source = File.read!(path),
          [{start, _}] <- Regex.scan(~r/class=(?:"|\{\[?")dropdown[ "]/, source, return: :index),
          tag = source |> binary_part(0, start) |> last_tag(),
          tag != "details",
          do: "#{path}: a dropdown on <#{tag}>"

    assert offenders == []
  end

  defp last_tag(prefix) do
    ~r/<([a-z][\w.-]*)[^<]*$/
    |> Regex.run(prefix, capture: :all_but_first)
    |> List.first()
  end
end
