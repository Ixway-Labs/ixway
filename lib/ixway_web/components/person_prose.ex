defmodule IxwayWeb.PersonProse do
  @moduledoc """
  What a page says when the narratives switch (ADR-0066,
  `insights.individual_narratives`) has withheld prose beside a named
  person, and where the reader goes to change it.

  The switch is one organization-wide setting, off by default, with no
  per-role override: an owner reads the same withheld row a member does.
  A page that said only "withheld — narratives off" sent an admin looking
  for a permission their role lacked. Every surface the switch governs —
  the Workforce person view, Sessions and Outputs — marks each withheld
  row briefly and states the reason once, in `Ixway.Org.Gate`'s words,
  with a link to the setting for a viewer who can change it.

  A notice is rendered only where prose existed and was withheld. Where
  labeling never produced any, there is nothing to withhold, and the page
  must not claim otherwise.
  """

  use Phoenix.Component

  import IxwayWeb.CoreComponents, only: [icon: 1]

  alias Ixway.Access
  alias Ixway.Operator.SettingPresentation
  alias Ixway.Org.Gate
  alias IxwayWeb.Configure.SettingRow

  @key "insights.individual_narratives"

  @doc "The switch's own row on its Configure tab."
  @spec setting_path() :: String.t()
  def setting_path do
    @key
    |> SettingPresentation.area()
    |> IxwayWeb.Configure.setting_path()
    |> Kernel.<>("#setting-" <> SettingRow.dom_key(@key))
  end

  @doc "Whether this viewer may change the switch (`configure_privacy`)."
  @spec can_change?(scope :: term()) :: boolean()
  def can_change?(nil), do: false
  def can_change?(scope), do: Access.allowed?(scope, :configure_privacy)

  attr :id, :string, required: true
  attr :what, :string, required: true, doc: "what was withheld, e.g. \"Session purposes\""
  attr :can_change, :boolean, required: true
  attr :class, :any, default: nil

  @doc "The reason, stated once above the rows it explains."
  @spec notice(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def notice(assigns) do
    assigns = assign(assigns, :reason, Gate.prose_withheld_reason())

    ~H"""
    <p id={@id} class={["flex items-start gap-1.5 text-xs text-base-content/60", @class]}>
      <.icon name="hero-eye-slash" class="mt-0.5 size-3.5 shrink-0" />
      <span>
        {@what} beside a named person are withheld. {@reason}
        <.link
          :if={@can_change}
          id={"#{@id}-setting"}
          navigate={setting_path()}
          class="link link-primary"
        >
          Open the setting
        </.link>
      </span>
    </p>
    """
  end

  attr :id, :string, default: nil
  attr :what, :string, required: true, doc: "the field, lower case, e.g. \"purpose\""

  @doc "The short per-row mark; the reason rides on hover."
  @spec mark(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def mark(assigns) do
    assigns = assign(assigns, :reason, Gate.prose_withheld_reason())

    ~H"""
    <span id={@id} class="text-xs italic text-base-content/60" title={@reason}>
      {@what} withheld
    </span>
    """
  end
end
