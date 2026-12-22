defmodule IxwayWeb.ControlsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias Ixway.Operator.Settings
  alias IxwayWeb.Controls

  @ms %{control: :duration, base: :ms, units: [:ms, :s, :min, :h], min: 1, step: 1}
  @minutes %{control: :duration, base: :min, units: [:min, :h], min: 1, max: 1440, step: 1}
  @bytes %{control: :bytes, min: 1, step: 1}
  @no_limit %{control: :number, min: 1, step: 1, none: %{value: "infinity", label: "No limit"}}
  @indefinite %{
    control: :duration,
    base: :d,
    units: [:d],
    min: 1,
    step: 1,
    none: %{value: nil, label: "Keep indefinitely"}
  }

  describe "submitted_value/3 turns what a control posts into the stored unit" do
    test "a duration is stored in its base unit whatever unit it was typed in" do
      assert Controls.submitted_value(@ms, %{"value" => "2", "value_unit" => "min"}) ==
               {:ok, "120000"}

      assert Controls.submitted_value(@ms, %{"value" => "1.5", "value_unit" => "s"}) ==
               {:ok, "1500"}

      assert Controls.submitted_value(@minutes, %{"value" => "8", "value_unit" => "h"}) ==
               {:ok, "480"}

      assert Controls.submitted_value(@minutes, %{"value" => "30", "value_unit" => "min"}) ==
               {:ok, "30"}
    end

    test "a duration that is not a whole number of its base unit is refused in words" do
      assert {:error, message} =
               Controls.submitted_value(@minutes, %{"value" => "0.5", "value_unit" => "min"})

      assert message =~ "whole number of minutes"
    end

    test "a unit the control does not offer is refused" do
      assert {:error, _} =
               Controls.submitted_value(@minutes, %{"value" => "5", "value_unit" => "ms"})

      assert {:error, _} =
               Controls.submitted_value(@bytes, %{"value" => "5", "value_unit" => "TiB"})
    end

    test "a size is stored in bytes" do
      assert Controls.submitted_value(@bytes, %{"value" => "32", "value_unit" => "MiB"}) ==
               {:ok, "33554432"}

      assert Controls.submitted_value(@bytes, %{"value" => "1.5", "value_unit" => "KiB"}) ==
               {:ok, "1536"}

      assert Controls.submitted_value(@bytes, %{"value" => "700", "value_unit" => "B"}) ==
               {:ok, "700"}
    end

    test "the no-limit switch wins over the number beside it" do
      assert Controls.submitted_value(@no_limit, %{"value" => "512", "value_none" => "true"}) ==
               {:ok, "infinity"}

      assert Controls.submitted_value(@no_limit, %{"value" => "512", "value_none" => "false"}) ==
               {:ok, "512"}

      assert Controls.submitted_value(@indefinite, %{
               "value" => "30",
               "value_unit" => "d",
               "value_none" => "true"
             }) == {:ok, ""}
    end

    test "money drops its currency sign and digit grouping" do
      money = %{control: :money, min: 0, min_exclusive: true, step: 0.01}
      assert Controls.submitted_value(money, %{"value" => "$1,250.50"}) == {:ok, "1250.50"}
    end

    test "chips normalize the current Erabi selection, including removal of every value" do
      chips = %{control: :chips}

      assert Controls.submitted_value(chips, %{"value" => ["Agent", "Task"]}) ==
               {:ok, "Agent,Task"}

      assert Controls.submitted_value(chips, %{
               "value" => ["Agent", "delegate", " Task ", "Task", ""]
             }) == {:ok, "Agent,delegate,Task"}

      assert Controls.submitted_value(chips, %{"value" => [""]}) == {:ok, ""}
      assert Controls.submitted_value(chips, %{}) == {:ok, ""}
    end

    test "a picker with Other posts one string: the listed choice, or what was typed" do
      control = %{control: :picker, other: :text}

      assert Controls.submitted_value(control, %{"value" => "glm-5.2", "value_other" => "x"}) ==
               {:ok, "glm-5.2"}

      assert Controls.submitted_value(control, %{
               "value" => Controls.other_value(),
               "value_other" => "  my-model  "
             }) == {:ok, "my-model"}

      # Not set clears; Other with nothing typed yet stages nothing.
      assert Controls.submitted_value(control, %{"value" => "", "value_other" => ""}) ==
               {:ok, ""}

      assert Controls.submitted_value(control, %{
               "value" => Controls.other_value(),
               "value_other" => ""
             }) == :error
    end

    test "a control of another field name reads its own aux fields" do
      assert Controls.submitted_value(@ms, %{"wait" => "3", "wait_unit" => "s"}, "wait") ==
               {:ok, "3000"}
    end
  end

  describe "display/2 picks the largest unit that states the value exactly" do
    test "durations" do
      assert Controls.display(@ms, 120_000) == {"2", :min}
      assert Controls.display(@ms, 1_500) == {"1500", :ms}
      assert Controls.display(@ms, 20) == {"20", :ms}
      assert Controls.display(@minutes, 10) == {"10", :min}
      assert Controls.display(@minutes, 480) == {"8", :h}
      assert Controls.display(@ms, nil) == {"", :ms}
    end

    test "sizes" do
      assert Controls.display(@bytes, 32 * 1_024 * 1_024) == {"32", :mib}
      assert Controls.display(@bytes, 128 * 1_024) == {"128", :kib}
      assert Controls.display(@bytes, 1_000) == {"1000", :b}
    end
  end

  test "every duration and size setting round-trips its current value through its control" do
    for %{key: key, control: %{control: kind} = control} <- Settings.definitions(),
        kind in [:duration, :bytes] do
      {:ok, %{value: value}} = Settings.resolve(key)

      if is_integer(value) do
        {amount, unit} = Controls.display(control, value)
        params = %{"value" => amount, "value_unit" => Controls.unit_value(unit)}
        assert {:ok, raw} = Controls.submitted_value(control, params), key
        assert Settings.cast(key, raw) == {:ok, value}, key
      end
    end
  end

  describe "components" do
    test "a toggle is a daisyUI toggle that always posts a value" do
      html =
        render_component(&Controls.toggle/1,
          id: "t",
          name: "setting[value]",
          checked: true,
          label: "Compress stored captures"
        )

      assert html =~ ~s(type="hidden" name="setting[value]" value="false")
      assert html =~ ~r/<input[^>]*type="checkbox"[^>]*class="toggle/
      assert html =~ "checked"
      refute html =~ "<select"
    end

    test "a segmented control is a radio group, one radio per option" do
      html =
        render_component(&Controls.segmented/1,
          id: "s",
          name: "q",
          value: "standard",
          options: [{"Light", "light"}, {"Standard", "standard"}, {"Frontier", "frontier"}]
        )

      assert html =~ ~s(role="radiogroup")
      assert length(Regex.scan(~r/type="radio"/, html)) == 3
      assert html =~ ~r/value="standard"[^>]*checked/
      refute html =~ "<select"
    end

    test "a number with no limit renders its switch, checked when the value is unlimited" do
      html =
        render_component(&Controls.number/1,
          id: "n",
          name: "setting[value]",
          value: :infinity,
          control: @no_limit
        )

      assert html =~ ~s(name="setting[value_none]")
      assert html =~ ~r/name="setting\[value_none\]"[^>]*value="true"[^>]*checked/
      refute html =~ "infinity"
    end

    test "a searchable picker bounds its list, offers a search box and truncates in the middle" do
      long = "openrouter/qwen/qwen3-235b-a22b-instruct-2507"

      html =
        render_component(&Controls.picker/1,
          id: "p",
          name: "setting[value]",
          value: long,
          "aria-labelledby": "model-label",
          options: [{long, long}, {"glm-5.2", "glm-5.2"}]
        )

      doc = LazyHTML.from_fragment(html)

      assert ["model-label"] =
               LazyHTML.attribute(LazyHTML.query(doc, "select#p"), "aria-labelledby")

      assert values(doc, "#p option[selected]") == [long]
      assert values(doc, "#p option") == ["", long, "glm-5.2"]
      assert ["IxwayPicker"] = LazyHTML.attribute(LazyHTML.query(doc, "#p-picker"), "phx-hook")

      assert ["ignore"] =
               LazyHTML.attribute(LazyHTML.query(doc, "#p-picker-control"), "phx-update")
    end

    test "a picker with Other lists the known options, Not set and Other" do
      doc =
        render_component(&Controls.other_picker/1,
          id: "m",
          name: "setting[value]",
          value: "glm-5.2",
          options: [{"glm-5.2", "glm-5.2", "ollama"}, {"qwen3", "qwen3"}]
        )
        |> LazyHTML.from_fragment()

      assert values(doc, "#m option") == [
               "",
               "glm-5.2",
               "qwen3",
               Controls.other_value()
             ]

      assert values(doc, "#m option[selected]") == ["glm-5.2"]
      assert LazyHTML.text(LazyHTML.query(doc, "#m option[value=__other__]")) =~ "Other…"
      # The box is there, empty, mono, and posts beside the picker's value.
      assert values(doc, "input.font-mono[name='setting[value_other]']") == [""]
    end

    test "a stored value outside the list shows as Other, with its text kept" do
      doc =
        render_component(&Controls.other_picker/1,
          id: "u",
          name: "setting[value]",
          type: "url",
          value: "https://llm.example.com/v1",
          options: [{"http://localhost:11434/v1", "http://localhost:11434/v1"}]
        )
        |> LazyHTML.from_fragment()

      assert values(doc, "#u option[selected]") == [Controls.other_value()]

      assert values(doc, "input[type=url][name='setting[value_other]']") == [
               "https://llm.example.com/v1"
             ]

      assert LazyHTML.text(LazyHTML.query(doc, "#u option[selected]")) =~ "Other…"
    end

    test "an unset value checks Not set, and an empty list still offers Other" do
      doc =
        render_component(&Controls.other_picker/1,
          id: "e",
          name: "setting[value]",
          value: nil,
          options: []
        )
        |> LazyHTML.from_fragment()

      assert values(doc, "#e option") == ["", Controls.other_value()]
      assert values(doc, "#e option[selected]") == [""]
    end
  end

  describe "row_menu/1" do
    setup do
      assigns = %{}

      html =
        rendered_to_string(~H"""
        <Controls.row_menu id="key-ci-menu" label="Actions for key ci-runner">
          <:item
            label="Edit"
            icon="hero-pencil-square"
            click="edit"
            values={%{id: "k1"}}
            id="key-ci-edit"
          />
          <:item label="View requests" navigate="/requests?key=k1" id="key-ci-requests" />
          <:item label="Export" href="/export/k1" />
          <:item label="Rotate" click="rotate" disabled id="key-ci-rotate" />
          <:item
            label="Revoke key"
            click="revoke"
            danger
            confirm="Revoke ci-runner?"
            target="#keys"
            id="key-ci-revoke"
          />
        </Controls.row_menu>
        """)

      %{doc: LazyHTML.from_fragment(html)}
    end

    test "the trigger is a labelled ghost icon button that opens a top-layer popover", %{doc: doc} do
      [button] = query(doc, "#key-ci-menu button.ix-row-menu-btn")
      assert attr_of(button, "class") =~ "btn btn-ghost btn-xs btn-square"
      assert attr_of(button, "aria-label") == "Actions for key ci-runner"
      assert attr_of(button, "aria-haspopup") == "menu"
      assert attr_of(button, "popovertarget") == "key-ci-menu-items"
      assert count(doc, "#key-ci-menu button .hero-ellipsis-horizontal") == 1

      [menu] = query(doc, "#key-ci-menu-items")
      assert attr_of(menu, "popover") == "auto"
      assert attr_of(menu, "role") == "menu"
      assert attr_of(menu, "aria-label") == "Actions for key ci-runner"
      assert attr_of(menu, "class") =~ "menu"
    end

    test "every item owns an icon column, a spacer when it has no icon", %{doc: doc} do
      assert count(doc, "#key-ci-menu-items [role=menuitem] .hero-pencil-square") == 1
      assert count(doc, "#key-ci-menu-items [role=menuitem] .ix-row-menu-gap") == 4
      assert count(doc, "#key-ci-edit .ix-row-menu-gap") == 0
      assert count(doc, "#key-ci-requests > .ix-row-menu-gap") == 1
      assert count(doc, "#key-ci-rotate > .ix-row-menu-gap") == 1
    end

    test "items are real buttons and links carrying their events and values", %{doc: doc} do
      assert count(doc, "#key-ci-menu-items [role=menuitem]") == 5

      [edit] = query(doc, "button#key-ci-edit[role=menuitem]")
      assert attr_of(edit, "phx-click") == "edit"
      assert attr_of(edit, "phx-value-id") == "k1"
      assert count(doc, "#key-ci-edit .hero-pencil-square") == 1

      [requests] = query(doc, "a#key-ci-requests[role=menuitem]")
      assert attr_of(requests, "href") == "/requests?key=k1"
      assert attr_of(requests, "data-phx-link") == "redirect"

      assert count(doc, ~s(a[role=menuitem][href="/export/k1"])) == 1
      assert [_] = query(doc, "button#key-ci-rotate[disabled]")
    end

    test "a danger item reads in the error colour and carries its confirmation", %{doc: doc} do
      [revoke] = query(doc, "button#key-ci-revoke")
      assert attr_of(revoke, "class") =~ "text-error"
      assert attr_of(revoke, "data-confirm") == "Revoke ci-runner?"
      assert attr_of(revoke, "phx-target") == "#keys"
      assert LazyHTML.text(revoke) =~ "Revoke key"
    end
  end

  describe "add_button/1" do
    test "is a small button with a plus icon that runs its click" do
      doc =
        LazyHTML.from_fragment(
          render_component(&Controls.add_button/1,
            id: "feed-add",
            label: "Add feed",
            click: "pricing_add",
            values: %{form: "feed"}
          )
        )

      [button] = query(doc, "button#feed-add")
      assert attr_of(button, "class") =~ "btn btn-sm"
      assert attr_of(button, "type") == "button"
      assert attr_of(button, "phx-click") == "pricing_add"
      assert attr_of(button, "phx-value-form") == "feed"
      assert count(doc, "#feed-add .hero-plus") == 1
      assert LazyHTML.text(button) =~ "Add feed"
    end

    test "can be disabled" do
      html =
        render_component(&Controls.add_button/1,
          id: "a",
          label: "Add key",
          click: "add",
          disabled: true
        )

      assert [_] = query(LazyHTML.from_fragment(html), "button#a[disabled]")
    end
  end

  defp query(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.to_list()
  defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()
  defp attr_of(node, name), do: node |> LazyHTML.attribute(name) |> List.first()

  defp values(doc, selector),
    do: doc |> LazyHTML.query(selector) |> LazyHTML.attribute("value")
end
