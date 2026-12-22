defmodule IxwayWeb.CoreComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias IxwayWeb.CoreComponents

  test "visible input errors identify the invalid field and preserve its help text" do
    for type <- ~w(text url password checkbox select textarea) do
      attrs = [
        type: type,
        id: "field",
        name: "example",
        value: nil,
        options: [],
        label: "Example",
        errors: ["Required", "Use a valid value"],
        "aria-describedby": "hint"
      ]

      doc = LazyHTML.from_fragment(render_component(&CoreComponents.input/1, attrs))
      field = LazyHTML.query(doc, ~s|[name="example"]:not([type="hidden"])|)
      assert LazyHTML.attribute(field, "aria-invalid") == ["true"], type
      assert LazyHTML.attribute(field, "aria-describedby") == ["hint field-errors"], type
      assert LazyHTML.query(doc, "#field-errors") |> LazyHTML.text() =~ "Use a valid value"
    end
  end
end
