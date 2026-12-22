defmodule IxwayWeb.FilterComponentsTest do
  @moduledoc """
  What the bar shows a reader about the values it offers: the human name on
  every option, the taxonomy's definition on the option's own `title`, and
  the ⓘ glossary for an axis that has definitions to give.

  The value posted is asserted alongside every label, because that is the
  invariant the labels are allowed to change nothing about.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Ixway.Query.Filter
  alias IxwayWeb.FilterComponents
  alias IxwayWeb.Filters

  defp bar(dims, entity, filter \\ nil) do
    filter = filter || Filter.new(entity)

    render_component(&FilterComponents.filter_bar/1,
      id: "filters",
      dims: dims,
      filter: filter,
      opts: [entity: entity],
      options: Filters.options_for(dims, entity)
    )
  end

  test "common filters stay visible and advanced active controls remain posted while folded" do
    filter =
      Filter.new(:requests)
      |> Filter.put({:model, :eq, "test-model"})
      |> Filter.put({:cost_usd, :gte, Decimal.new("1")})

    html =
      render_component(&FilterComponents.filter_bar/1,
        id: "filters",
        dims: [:model, :cost_usd],
        filter: filter,
        opts: [entity: :requests],
        options: %{model: ["test-model"]}
      )

    assert [_] = find(html, "#filter-advanced")
    assert html =~ "1 active"
    assert [_] = find(html, "#filter-advanced input[name=cost_min][value='1']")
    assert find(html, "#filter-advanced #filter-model") == []
    assert [_] = find(html, ".ix-filter-grid #filter-model")
  end

  test "entity profiles expose Output Kind and application Environment" do
    for {entity, dims, visible} <- [
          {:outputs, [:kind, :repository, :confidence], "kind"},
          {:runs, [:environment, :release, :cohort], "environment"}
        ] do
      html =
        render_component(&FilterComponents.filter_bar/1,
          id: "filters",
          dims: dims,
          filter: Filter.new(entity),
          opts: [entity: entity],
          options: %{}
        )

      assert [_] =
               find(html, "#filters > .ix-filter-controls > .ix-filter-grid #filter-#{visible}")

      assert find(html, "#filter-advanced #filter-#{visible}") == []
    end
  end

  test "page priorities order controls once and preserve active advanced fields" do
    filter = Filter.new(:outputs) |> Filter.put({:confidence, :eq, "exact"})

    html =
      render_component(&FilterComponents.filter_bar/1,
        id: "filters",
        dims: [:kind, :repository, :confidence],
        primary: [:repository, :kind, :kind],
        filter: filter,
        opts: [entity: :outputs],
        options: %{}
      )

    assert [_] = find(html, "#filter-kind")
    assert [_] = find(html, "#filter-repository")
    assert [_] = find(html, "#filter-advanced #filter-confidence option[value=exact][selected]")
    assert html =~ "1 active"
    {repository, _} = :binary.match(html, ~s(id="filter-repository"))
    {kind, _} = :binary.match(html, ~s(id="filter-kind"))
    assert repository < kind
  end

  # The visible controls and Clear are one block that wraps whole beside or
  # below the window; its width in controls is what `app.css` sizes it by.
  test "the visible controls and Clear wrap as one block, sized by how many it holds" do
    html =
      render_component(&FilterComponents.filter_bar/1,
        id: "filters",
        dims: [:window, :model, :backend, :principal, :org_unit, :cost_usd],
        primary: [:model, :backend, :principal, :org_unit],
        filter: Filter.new(:requests),
        opts: [entity: :requests],
        options: %{}
      )

    assert [block] = find(html, "#filters > .ix-filter-controls")
    assert LazyHTML.attribute(block, "style") == ["--ix-filter-controls: 4"]
    assert length(find(html, "#filters > .ix-filter-controls > .ix-filter-grid > div")) == 4
    assert [_] = find(html, "#filters > .ix-filter-controls > #filter-clear")
    assert [_] = find(html, "#filters > .ix-filter-window")
    assert find(html, "#filters > .ix-filter-grid") == []
  end

  describe "a select's options" do
    test "read as phrases while still posting the stored token" do
      html = bar([:kind], :sessions)

      assert html =~ ~s(value="pull_request")
      assert html =~ "Pull request"
      assert html =~ "Code change"
      refute html =~ ">code_change<"
    end

    test "carry the taxonomy's definition as the option's own tooltip" do
      html = bar([:archetype], :sessions)

      assert html =~ ~s(title="repeated diagnose, change, verify cycles")
      assert html =~ "Debug loop"
    end

    test "a value that arrived by link keeps its place, humanized" do
      filter = Filter.new(:sessions) |> Filter.put({:archetype, :eq, "build_out"})
      html = bar([:archetype], :sessions, filter)

      assert html =~ ~s(value="build_out")
      assert html =~ "Build out"
    end
  end

  describe "the field's own help" do
    test "the label carries the field description on a delayed tooltip" do
      html = bar([:kind], :sessions)

      # The shared top-layer tip, never daisyUI's clipped CSS tooltip.
      refute html =~ "tooltip"
      assert html =~ ~s(data-tip="the labeler found a work product of this kind in the session")
    end

    test "an axis with definitions offers a glossary of every value" do
      html = bar([:activity], :turns)

      assert html =~ "What each Activity value means"
      # An (i) whose glossary opens in the top layer, so a filter bar inside a
      # panel cannot clip it.
      assert [_] = find(html, ~s(.ix-info .ix-info-pop[popover="manual"] .ix-glossary-body dl))
      # every entry, name and meaning
      assert html =~ "Diagnose"
      assert html =~ "investigate a failure or anomaly to find its cause"
    end

    test "a field whose values have no definitions offers no glossary button" do
      html = bar([:status], :requests)

      assert html =~ "OK"
      refute html =~ "What each Status value means"
    end
  end

  defp find(html, selector),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> Enum.to_list()

  # A name drawn beside a control is not its name until something ties the
  # two together: without `<label for>` a screen reader announced every
  # select in the bar as an unnamed "combo box, any".
  describe "a control's name" do
    test "is a label for the select it names" do
      html = bar([:kind], :sessions)

      assert [select] = find(html, "select[id]")
      [id] = LazyHTML.attribute(select, "id")
      assert [label] = find(html, ~s(label[for="#{id}"]))
      assert LazyHTML.text(label) =~ "Product kind"
    end

    test "is a label for a typed input" do
      html = bar([:user], :requests)

      assert [_input] = find(html, ~s(input#filter-user[type="text"]))
      assert [_label] = find(html, ~s(label[for="filter-user"]))
    end

    test "names the multi-select with a real label and keeps native selected values" do
      html = bar([:routing_outcome], :requests)
      assert [_] = find(html, "select#filter-outcome[multiple][name='outcome[]']")
      assert [_] = find(html, "label[for='filter-outcome']")
      assert [_] = find(html, "#filter-outcome-picker[phx-hook=IxwayPicker]")
    end

    test "a shared link keeps every selected option in the native field" do
      filter = Filter.new(:requests) |> Filter.put({:routing_outcome, :in, ["a", "b"]})

      html =
        render_component(&FilterComponents.filter_bar/1,
          id: "filters",
          dims: [:routing_outcome],
          filter: filter,
          opts: [entity: :requests],
          options: %{routing_outcome: ["a", "b", "c"]}
        )

      assert length(find(html, "#filter-outcome option[selected]")) == 2
      assert [_] = find(html, "#filter-outcome option[value=a][selected]")
      assert [_] = find(html, "#filter-outcome option[value=b][selected]")
    end
  end

  describe "the window picker" do
    defp picker(params, presets) do
      filter = Filters.parse(params, [:window], entity: :requests, default_window: :week)

      render_component(&FilterComponents.window_picker/1,
        prefix: "filter",
        filter: filter,
        presets: presets
      )
    end

    test "offers the space's set, plus a window a link brought, checked" do
      html = picker(%{}, Filters.org_presets())

      assert Enum.map(find(html, "input[name=window]"), &LazyHTML.attribute(&1, "value")) ==
               [["day"], ["week"], ["month"]]

      assert [_] = find(html, "#filter-window-week[checked]")

      for {raw, presets} <- [
            {"quarter", Filters.org_presets()},
            {"all", Filters.list_presets()},
            {"hour", Filters.org_presets()},
            {"this_month", Filters.money_presets()},
            {"last_month", Filters.money_presets()}
          ] do
        html = picker(%{"window" => raw}, presets)
        assert [_] = find(html, "#filter-window-#{raw}[checked]"), raw
        assert length(find(html, "input[name=window][checked]")) == 1, raw
      end
    end

    test "the month choice is a month field, not a button, opening on the current month" do
      html = picker(%{}, Filters.money_presets())

      assert find(html, "#filter-window-calendar_month") == []
      assert [_] = find(html, ".ix-window-month #filter-month")
      assert html =~ "Month"

      this_month =
        DateTime.utc_now() |> DateTime.to_date() |> Date.to_iso8601() |> binary_part(0, 7)

      assert [_] = find(html, "#filter-month input[name=month][max='#{this_month}']")
      assert month_field_value(html) in [nil, ""]

      assert find(picker(%{}, Filters.org_presets()), "#filter-month") == []
    end

    test "a chosen month shows in the month field, not as an open custom range" do
      html =
        picker(
          %{"from" => "2026-10-01T00:00:00Z", "to" => "2026-11-01T00:00:00Z"},
          Filters.money_presets()
        )

      assert [_] = find(html, "#filter-month input[name=month][value='2026-10']")
      assert find(html, "#filter-custom-range[open]") == []
      assert find(html, "input[name=window][checked]") == []

      # Any other range opens the custom range, as before.
      html =
        picker(
          %{"from" => "2026-10-02T00:00:00Z", "to" => "2026-11-01T00:00:00Z"},
          Filters.money_presets()
        )

      assert [_] = find(html, "#filter-custom-range[open]")
      assert month_field_value(html) in [nil, ""]
    end
  end

  defp month_field_value(html) do
    [input] = find(html, "#filter-month input[name=month]")

    case LazyHTML.attribute(input, "value") do
      [value] -> value
      [] -> nil
    end
  end

  describe "values that are names rather than a closed list" do
    test "are left exactly as stored" do
      # A model name is not prose and must not be title-cased: it is the
      # string an operator types into a provider console.
      html =
        render_component(&FilterComponents.filter_bar/1,
          id: "filters",
          dims: [:model],
          filter: Filter.new(:spend) |> Filter.put({:model, :eq, "claude-opus-4-6"}),
          opts: [entity: :spend],
          options: %{model: ["claude-opus-4-6"]}
        )

      assert html =~ "claude-opus-4-6"
      refute html =~ "Claude opus"
    end
  end
end
