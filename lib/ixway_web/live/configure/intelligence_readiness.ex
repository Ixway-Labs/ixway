defmodule IxwayWeb.Configure.IntelligenceReadiness do
  @moduledoc """
  The readiness checklist on Settings › Intelligence’s Labeling tab: one row per
  feature, each Ready, Needs setup or Off, with one line saying what is
  missing or what the reader goes without, and for anything not ready a link
  to the field that changes it (or the one action that fixes it).

  Every state is read from the function that decides whether the feature
  runs, never inferred from the settings alone:
  `Ixway.Observe.Extract.configured_backend/0` and its tiers,
  `Ixway.Ask.Config.prerequisites/0`, `Ixway.Intel.configured?/0`, the
  categories policy and the System One connection it names. **Off** is a
  choice the operator made or left at its default; **Needs setup** means it
  was chosen and something it needs is missing, so it does not run.

  Nothing here writes. The one action a row offers stages creating one of
  ixway's own role keys in the page's draft (`IxwayWeb.Configure.RoleKeyChange`).
  """

  use IxwayWeb, :html

  alias Ixway.Intelligence.Readiness

  defdelegate key_roles(), to: Readiness
  defdelegate key?(role), to: Readiness
  defdelegate rows(scope), to: Readiness

  attr :rows, :list, required: true
  attr :can_manage, :boolean, required: true

  @doc """
  The checklist: what needs setup first, then what is off, each on its own
  line with the state as a glyph and a word, what is lost, and the fix. Ready
  features share one closing line, so the list stays short once most of it is
  done. Settings › Setup's readiness list is the full-width version of the
  same anatomy.

  It is a `<details>` whose summary is the head line: the overall state and
  the count, or "Intelligence fully configured" once every feature is ready.
  It renders open while anything is not ready and closed once all are. Its
  `data-open-key` names what is not ready, so a feature that breaks later
  opens it again; a patch never closes it on a reader (ADR-0174).
  """
  @spec checklist(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def checklist(assigns) do
    {ready, pending} = Enum.split_with(assigns.rows, &(&1.state == :ready))
    pending = Enum.sort_by(pending, &if(&1.state == :needs_setup, do: 0, else: 1))

    overall =
      cond do
        pending == [] -> :ready
        Enum.any?(pending, &(&1.state == :needs_setup)) -> :needs_setup
        true -> :off
      end

    assigns =
      assign(assigns,
        ready: length(ready),
        ready_rows: ready,
        pending: pending,
        overall: overall,
        open_key: pending |> Enum.map(& &1.id) |> Enum.sort() |> Enum.join(" ")
      )

    ~H"""
    <details
      id="intelligence-readiness"
      open={@overall != :ready}
      data-open-key={@open_key}
      class="ix-setup ix-readiness-list mb-6"
    >
      <summary
        id="intelligence-readiness-summary"
        class={["ix-setup-head", "is-#{tone(@overall)}"]}
      >
        <span :if={@overall == :ready} id="intelligence-readiness-title">
          <span aria-hidden="true">{glyph(:ready)}</span> {word(:ready)} · Intelligence fully configured
        </span>
        <span :if={@overall != :ready} id="intelligence-readiness-title">
          Readiness · <span aria-hidden="true">{glyph(@overall)}</span> {summary_word(@overall)}
        </span>
        <span>{@ready} of {length(@rows)} ready</span>
      </summary>
      <div
        :for={row <- @pending}
        id={"intelligence-readiness-row-#{row.id}"}
        data-state={row.state}
        class={["ix-setup-row", "is-#{tone(row.state)}"]}
      >
        <span class="ix-setup-state">
          <span aria-hidden="true">{glyph(row.state)}</span> {word(row.state)}
        </span>
        <div class="ix-setup-body">
          <p class="ix-setup-title">{row.title}</p>
          <p class="ix-setup-detail">{row.detail}</p>
        </div>
        <div :if={row.state != :ready} class="ix-setup-actions">
          <button
            :if={match?({:create_key, _}, row.action)}
            id={"intelligence-readiness-create-key-#{elem(row.action, 1)}"}
            type="button"
            phx-click="stage_role_key"
            phx-value-role={elem(row.action, 1)}
            disabled={!@can_manage}
            class="btn btn-outline btn-sm"
          >
            Create the {key_noun(elem(row.action, 1))}
          </button>
          <.link
            :if={row.fix}
            id={"intelligence-readiness-fix-#{row.id}"}
            patch={row.fix.path}
            class="link ix-setup-where"
          >
            {row.fix.label} →
          </.link>
        </div>
      </div>
      <div :if={@ready_rows != []} id="intelligence-readiness-ready" class="ix-setup-row is-ready">
        <span class="ix-setup-state">
          <span aria-hidden="true">{glyph(:ready)}</span> {word(:ready)}
        </span>
        <p class="ix-setup-body ix-setup-title">
          <%= for {row, index} <- Enum.with_index(@ready_rows) do %>
            <span :if={index > 0} aria-hidden="true"> · </span>
            <span
              id={"intelligence-readiness-row-#{row.id}"}
              data-state={row.state}
              title={row.detail}
            >
              {row.title}
            </span>
          <% end %>
        </p>
      </div>
    </details>
    """
  end

  defp key_noun("extraction"), do: "labeling key"
  defp key_noun("classification"), do: "escalation key"
  defp key_noun("ask"), do: "Ask key"

  defp summary_word(:needs_setup), do: word(:needs_setup)
  defp summary_word(:off), do: "Some features off"

  defp tone(:ready), do: "ready"
  defp tone(:needs_setup), do: "warn"
  defp tone(:off), do: "unset"

  defp glyph(:ready), do: "✓"
  defp glyph(:needs_setup), do: "↷"
  defp glyph(:off), do: "◌"

  defp word(:ready), do: "Ready"
  defp word(:needs_setup), do: "Needs setup"
  defp word(:off), do: "Off"
end
