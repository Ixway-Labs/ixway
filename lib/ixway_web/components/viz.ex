defmodule IxwayWeb.Viz do
  @moduledoc """
  The chart/table toggle (display rule R1): a chart by default, the same
  figures as a table one click away.

      <.viz id="spend-trend" title="Spend by day">
        <:info>Priced requests only.</:info>
        <:chart><Charts.line … unit={:usd} /></:chart>
        <:table><Charts.table … /></:table>
      </.viz>

  Both slots are always in the DOM; the unselected one is hidden by CSS, so
  exact values stay reachable to screen readers and tests. Toggling is a
  client-side `JS` command and never round-trips. `assets/js/chart_toggle.js`
  only remembers the viewer's choice per viz id in `localStorage`, and with it
  unavailable the server's `default` stands.

  A chart drawn from spend can offer the same figures in tokens, for a
  deployment whose requests carry no price:

      <.viz id="spend-by-model" title="Spend by model">
        <:chart><Charts.donut … unit={:usd} /></:chart>
        <:tokens><Charts.donut … unit={:tokens} /></:tokens>
        <:table>…cost and tokens columns…</:table>
      </.viz>

  The `tokens` slot adds a second Cost | Tokens switch beside Chart | Table,
  built the same way (`data-measure` on the wrapper, a `JS` command). It
  chooses between the two chart renderings only; the table carries both
  measures. The viewer's pick is one `localStorage` value shared by every viz
  that has the slot, so a deployment without prices chooses Tokens once.
  """

  use Phoenix.Component

  alias Phoenix.LiveView.JS

  attr :id, :string, required: true
  attr :title, :string, default: nil

  attr :label, :string,
    default: nil,
    doc: "Toggle group label when the panel already names the chart"

  attr :panel_toggle, :boolean,
    default: false,
    doc: "The enclosing panel renders the Chart/Table control in its header."

  attr :default, :string, values: ~w(chart table), default: "chart"
  attr :class, :any, default: nil
  slot :info
  slot :chart, required: true
  slot :tokens, doc: "the chart measured in tokens; adds the Cost | Tokens switch"
  slot :table, required: true

  @spec viz(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def viz(assigns) do
    ~H"""
    <div
      id={@id}
      phx-hook="ChartToggle"
      data-view={@default}
      data-measure={@tokens != [] && "cost"}
      data-viz-id={@id}
      class={["ix-viz", @class]}
    >
      <div :if={!@panel_toggle || @title || @info != [] || @tokens != []} class="ix-viz-head">
        <h3 :if={@title} class="ix-viz-title">{@title}</h3>
        <span :if={@info != []} class="ix-viz-info">{render_slot(@info)}</span>
        <div
          :if={@tokens != []}
          class="ix-window"
          role="group"
          aria-label={"#{@label || @title || "Chart"} measure"}
        >
          <button
            :for={measure <- ~w(cost tokens)}
            id={"#{@id}-measure-#{measure}"}
            type="button"
            data-measure-set={measure}
            aria-pressed={to_string(measure == "cost")}
            phx-click={measure(@id, measure)}
          >
            {String.capitalize(measure)}
          </button>
        </div>
        <.display_switch
          :if={!@panel_toggle}
          id={@id}
          label={@label || @title || "Chart"}
          default={@default}
        />
      </div>
      <div id={"#{@id}-chart"} class="ix-viz-chart">
        <%= if @tokens == [] do %>
          {render_slot(@chart)}
        <% else %>
          <div id={"#{@id}-as-cost"} class="ix-viz-cost">{render_slot(@chart)}</div>
          <div id={"#{@id}-as-tokens"} class="ix-viz-tokens">{render_slot(@tokens)}</div>
        <% end %>
      </div>
      <div id={"#{@id}-table"} class="ix-viz-table">{render_slot(@table)}</div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :default, :string, default: "chart"

  @spec display_switch(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def display_switch(assigns) do
    ~H"""
    <div id={"#{@id}-switch"} class="ix-window" role="group" aria-label={"#{@label} display"}>
      <button
        :for={view <- ~w(chart table)}
        id={"#{@id}-show-#{view}"}
        type="button"
        data-view-set={view}
        aria-controls={"#{@id}-#{view}"}
        aria-pressed={to_string(@default == view)}
        phx-click={show(@id, view)}
      >
        {String.capitalize(view)}
      </button>
    </div>
    """
  end

  defp show(id, view) do
    other = if view == "chart", do: "table", else: "chart"

    "##{id}"
    |> then(&JS.set_attribute(%JS{}, {"data-view", view}, to: &1))
    |> JS.set_attribute({"aria-pressed", "true"}, to: "##{id}-show-#{view}")
    |> JS.set_attribute({"aria-pressed", "false"}, to: "##{id}-show-#{other}")
    |> JS.dispatch("ixway:viz-view", to: "##{id}", detail: %{view: view})
  end

  defp measure(id, measure) do
    other = if measure == "cost", do: "tokens", else: "cost"

    "##{id}"
    |> then(&JS.set_attribute(%JS{}, {"data-measure", measure}, to: &1))
    |> JS.set_attribute({"aria-pressed", "true"}, to: "##{id}-measure-#{measure}")
    |> JS.set_attribute({"aria-pressed", "false"}, to: "##{id}-measure-#{other}")
  end
end
