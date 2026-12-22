defmodule IxwayWeb.Configure.AccessSignin do
  @moduledoc """
  Access › Security: the organization's browser session and authentication
  policies (`security.*`), rendered and answered inside `IxwayWeb.AccessLive`.
  It moved there from Instance › Sign-in so a security administrator can
  change it (ADR-0260), and was the Sign-in tab until it took the name of the
  settings it holds; `?tab=signin` still opens it (`IxwayWeb.Configure`'s
  `retired_tabs`). The module keeps its name.

  ## Who changes it

  The tab opens to a role holding `configure_signin` (`visible?/1`): owners,
  operators and security administrators. Each row saves through
  `Ixway.Operator.Settings.put_checked/5` under that capability, so a forged
  event from anyone else is refused there as well as here. `Ixway.ManagedPolicy`
  allows managed organizations to set their idle timeout and authenticator
  requirements.

  ## The one save convention

  The rows are `IxwayWeb.Configure.SettingRow`'s and stage into the one
  review bar (`IxwayWeb.Configure.Review`), so the dialog, its consequence
  lines and verification in place are the settings pages' own. AccessLive
  assigns `:area` and `:tab`, which name the draft's page, and `init/1` starts
  the review with this tab's `load/1` as its reload. Each event runs inside
  one checked command (`IxwayWeb.CheckedCommand.run_policy/4`), as
  `IxwayWeb.AccessPolicy.event/5` does for `IxwayWeb.SettingsLive`, so a
  review commits as one transaction or not at all.
  """

  use IxwayWeb, :html

  alias Ixway.Operator.SettingsCache
  alias IxwayWeb.AccessPolicy
  alias IxwayWeb.Configure.{Review, Save, SettingRow}

  @all_roles "security.require_mfa_for_all_roles"
  @authority_roles "security.require_mfa_for_authority_roles"

  @events ~w(stage_setting stage_reset unstage_setting discard_draft open_review close_review save_draft verify_review restore_setting)

  @doc "The events this tab answers: the review bar's and History's Restore."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc "Whether `scope` may open Access › Security (`IxwayWeb.AccessPolicy.signin_manager?/1`)."
  @spec visible?(scope :: term()) :: boolean()
  def visible?(scope), do: AccessPolicy.signin_manager?(scope)

  @doc "The assigns the tab reads, set once on mount; the rows load when it opens."
  @spec init(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def init(socket) do
    if Phoenix.LiveView.connected?(socket),
      do: Phoenix.PubSub.subscribe(Ixway.PubSub, SettingsCache.topic())

    socket
    |> assign(area: "access", signin_rows: [])
    |> Review.init(reload: &load/1)
  end

  @doc "Opens the tab: reads its rows and puts back a draft carried through sign-in."
  @spec open(socket :: Phoenix.LiveView.Socket.t(), params :: map()) ::
          Phoenix.LiveView.Socket.t()
  def open(socket, params) do
    socket = load(socket)

    case params["draft"] do
      token when is_binary(token) -> Review.restore(socket, token)
      _none -> socket
    end
  end

  @doc "Reads the tab's rows again: on opening it, after a save, or a change from elsewhere."
  @spec load(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load(socket),
    do:
      assign(
        socket,
        :signin_rows,
        SettingRow.page_groups(SettingRow.settings(), "access", "security")
      )

  @doc "A sign-in setting changed elsewhere; the open tab shows it."
  @spec refresh(socket :: Phoenix.LiveView.Socket.t(), key :: String.t()) ::
          Phoenix.LiveView.Socket.t()
  def refresh(%{assigns: %{tab: "security"}} = socket, "security." <> _), do: load(socket)
  def refresh(socket, _key), do: socket

  @doc """
  Answers one of `events/0` inside one checked command, admitted to a role
  holding `configure_signin`. Save checks assurance itself, so a lapse opens
  verification in the dialog rather than a refusal.
  """
  @spec handle_event(event :: String.t(), params :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event(event, params, socket) do
    IxwayWeb.CheckedCommand.run_policy(
      socket.assigns.current_scope,
      &visible?/1,
      fn -> dispatch(event, params, socket) end,
      fn -> {:noreply, AccessPolicy.command_refused(socket, :configure_signin)} end
    )
  end

  defp dispatch("stage_setting", %{"setting" => %{"key" => @all_roles}} = params, socket) do
    {:noreply, socket} = Review.handle_event("stage_setting", params, socket)
    draft = Review.draft(socket.assigns)

    if Map.has_key?(draft, @authority_roles) && all_required?(socket.assigns.signin_rows, draft),
      do: Review.handle_event("unstage_setting", %{"key" => @authority_roles}, socket),
      else: {:noreply, socket}
  end

  defp dispatch("restore_setting", params, socket),
    do: Save.handle_event("restore_setting", params, socket)

  defp dispatch(event, params, socket), do: Review.handle_event(event, params, socket)

  # Reset restores the default for this customer-owned, off-by-default switch.
  defp all_required?(rows, draft) do
    case draft[@all_roles] do
      %{value: value} ->
        value == true

      nil ->
        Enum.any?(rows, fn {_group, settings} ->
          Enum.any?(settings, &(&1.key == @all_roles and &1.value == true))
        end)
    end
  end

  defp inherit_requirement(groups, false), do: groups

  defp inherit_requirement(groups, true) do
    for {group, rows} <- groups do
      {group,
       Enum.map(rows, fn
         %{key: @authority_roles} = row ->
           Map.merge(row, %{value: true, inherited: "Required for all roles"})

         row ->
           row
       end)}
    end
  end

  attr :rows, :list, required: true
  attr :draft, :map, required: true
  attr :stage_errors, :map, required: true
  attr :review, :atom, default: nil
  attr :review_refusal, :any, default: nil
  attr :review_return, :string, default: nil
  attr :review_trigger, :boolean, default: false
  attr :scope, :any, required: true

  @doc "The Security tab: its setting rows, the review bar and the review dialog."
  @spec tab(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def tab(assigns) do
    assigns =
      assign(
        assigns,
        :groups,
        assigns.rows
        |> SettingRow.with_draft(assigns.draft, assigns.stage_errors)
        |> inherit_requirement(all_required?(assigns.rows, assigns.draft))
      )

    ~H"""
    <section
      id="access-security-tab"
      class="space-y-4"
      phx-hook="SettingsNavigation"
      data-settings-locations="{}"
    >
      <p class="max-w-prose text-sm text-muted">
        Set when browser sessions expire and who needs an authenticator for protected changes.
        <.link href={Ixway.Docs.url("access#reauthentication")} target="_blank" class="link">
          Browser sessions and sign-in
        </.link>
      </p>
      <p class="max-w-prose text-sm text-muted">
        Your own password and authenticator: <.link
          id="access-security-account"
          navigate={~p"/users/security"}
          class="link"
        >Account security</.link>.
      </p>

      <IxwayWeb.UserLive.Security.change_notice
        :if={@scope.user.identity_source == "external" && !Ixway.Access.assured?(@scope)}
        id="access-security-verification"
        action_id="verify-access-security"
        scope={@scope}
        return_to="/configure/access?tab=security"
      />
      <div id="access-security-settings">
        <SettingRow.page area="access" tab="security" groups={@groups} scope={@scope} />
      </div>

      <Review.bar :if={@draft != %{}} count={map_size(@draft)} label="Access › Security" />
    </section>

    <Review.dialog
      :if={@review && @draft != %{}}
      mode={@review}
      entries={Review.entries(@draft)}
      refusal={@review_refusal}
      return_to={@review_return}
      trigger={@review_trigger}
      scope={@scope}
    />
    """
  end
end
