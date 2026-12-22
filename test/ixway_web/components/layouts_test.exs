defmodule IxwayWeb.LayoutsTest do
  @moduledoc """
  The two connection toasts in `IxwayWeb.Layouts.flash_group/1` and what
  each tells the reader: a dropped socket names the gateway rather than the
  reader's network, and a crash-and-remount — which discards unsaved input —
  says so and stays until dismissed instead of vanishing on reconnect.
  """

  use ExUnit.Case, async: true

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias IxwayWeb.Layouts

  test "a page-only change sends only the changed slot content" do
    assigns = %{
      __changed__: %{sample: true},
      sample: "updated reading",
      scope: %{user: %{usage_analytics_opt_out: false}},
      shell: %{admission: %{}, mode: :all, portal_url: nil, views: %{items: [], total: 0}}
    }

    page = ~H"""
    <Layouts.app current_scope={@scope} flash={%{}} active={:queue} shell={@shell}>
      <p>{@sample}</p>
    </Layouts.app>
    """

    assert changed_values(page) == ["updated reading"]
  end

  defp changed_values(%Phoenix.LiveView.Rendered{dynamic: dynamic}),
    do: dynamic.(true) |> Enum.flat_map(&changed_values/1)

  defp changed_values(nil), do: []
  defp changed_values(value), do: [value]

  defp flash_group do
    render_component(&Layouts.flash_group/1, flash: %{})
    |> LazyHTML.from_fragment()
  end

  defp one(doc, selector) do
    assert [node] = doc |> LazyHTML.query(selector) |> Enum.to_list()
    node
  end

  test "a dropped connection blames the gateway, and clears when it is back" do
    toast = flash_group() |> one("#client-error")

    assert LazyHTML.text(toast) =~ "Lost connection. Reconnecting…"
    refute LazyHTML.text(toast) =~ "find the internet"
    assert [_hide] = LazyHTML.attribute(toast, "phx-connected")
  end

  test "a crash says the last change may be lost, and outlives the reconnect" do
    toast = flash_group() |> one("#server-error")

    assert LazyHTML.text(toast) =~ "Your last change may not have been saved"
    refute LazyHTML.text(toast) =~ "Something went wrong"
    # Shown by the disconnect, never hidden by the reconnect: the reconnect
    # is the moment the reader's input is already gone.
    assert [_show] = LazyHTML.attribute(toast, "phx-disconnected")
    assert LazyHTML.attribute(toast, "phx-connected") == []
    # Dismissible, like every toast.
    assert [_click] = LazyHTML.attribute(toast, "phx-click")
  end

  test "the theme toggle's buttons carry a name and the pressed state of the default" do
    doc = render_component(&Layouts.theme_toggle/1, %{}) |> LazyHTML.from_fragment()

    buttons = doc |> LazyHTML.query("button[data-phx-theme]") |> Enum.to_list()

    assert Enum.map(buttons, &{LazyHTML.attribute(&1, "aria-label"), pressed(&1)}) == [
             {["System theme"], ["true"]},
             {["Light theme"], ["false"]},
             {["Dark theme"], ["false"]}
           ]
  end

  defp pressed(button), do: LazyHTML.attribute(button, "aria-pressed")
end
