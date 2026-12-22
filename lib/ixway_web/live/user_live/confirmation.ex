defmodule IxwayWeb.UserLive.Confirmation do
  @moduledoc "Confirms a magic-link sign-in and presents any pending invitation for review."

  use IxwayWeb, :live_view

  alias Ixway.Accounts
  alias IxwayWeb.UserAuth

  attr :review, :map, required: true
  attr :show_deadline, :boolean, default: true

  @spec invitation_review(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def invitation_review(assigns) do
    ~H"""
    <section id="invitation-review" class="ix-auth-card space-y-3">
      <h2 class="font-semibold">Review your invitation</h2>
      <dl class="grid gap-2">
        <div>
          <dt>Access to</dt><dd>
            {if @review.project, do: "Project · #{@review.project}", else: "Organization"}
          </dd>
        </div>
        <div>
          <dt>Role</dt><dd>{IxwayWeb.RoleMatrix.role_label(@review.role)}</dd>
        </div>
        <div>
          <dt>Additional disclosure permissions</dt>
          <dd>
            {case @review.disclosures do
              [] -> "None"
              fields -> Enum.map_join(fields, ", ", &disclosure_label/1)
            end}
          </dd>
        </div>
        <div :if={@show_deadline}>
          <dt>Respond before</dt><dd>{IxwayWeb.TimeText.display(@review.expires_at, :minute)}</dd>
        </div>
        <div :if={@review.grant_expires_at}>
          <dt>Project access expires</dt><dd>{@review.grant_expires_at}</dd>
        </div>
      </dl>
    </section>
    """
  end

  defp disclosure_label(:people_read), do: "People and identity"
  defp disclosure_label(:content_read), do: "Captured content"
  defp disclosure_label(:export_aggregate), do: "Aggregate exports"
  defp disclosure_label(:export_content), do: "Content exports"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={IxwayWeb.NavState.shell(@current_scope)}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
    >
      <div class="ix-auth mx-auto">
        <div :if={@user} class="text-center">
          <.header>Welcome {@user.email}</.header>
        </div>

        <div :if={@login_error} id="magic-link-access-required" class="ix-auth-card">
          <.header>Account access required</.header>
          <p :if={@login_error == :admission_required}>
            Your email link is valid, but this account has not been admitted to the organization.
            Accept a current invitation or ask an organization owner for one.
          </p>
          <p :if={@login_error == :credential_recovery_required}>
            This account needs credential recovery before email sign-in can finish.
            Ask the deployment operator for help.
          </p>
          <.link
            :if={@login_error == :admission_required}
            navigate={~p"/users/register"}
            class="font-semibold text-primary-text"
          >
            Accept an invitation
          </.link>
          <.link navigate={UserAuth.login_path(@return_to)} class="font-semibold text-primary-text">
            Back to log in
          </.link>
        </div>

        <.invitation_review :if={@review} review={@review} />
        <.form
          :if={@user && (@review || !@user.confirmed_at)}
          for={@form}
          id="confirmation_form"
          class="ix-auth-card"
          phx-mounted={JS.focus_first()}
          phx-submit="submit"
          action={~p"/users/log-in?_action=confirmed"}
          phx-trigger-action={@trigger_submit}
        >
          <input type="hidden" name={@form[:token].name} value={@form[:token].value} />
          <input :if={@review} type="hidden" name="user[invitation_decision]" value="accept" />
          <input :if={@return_to} type="hidden" name="user[return_to]" value={@return_to} />
          <.button
            name={@form[:remember_me].name}
            value="true"
            phx-disable-with="Confirming..."
            class="btn btn-primary w-full"
          >
            {if @review,
              do: "Accept invitation and stay logged in",
              else: "Confirm and stay logged in"}
          </.button>
          <.button phx-disable-with="Confirming..." class="btn btn-primary btn-soft w-full mt-2">
            {if @review, do: "Accept invitation and log in", else: "Confirm and log in only this time"}
          </.button>
        </.form>

        <.form
          :if={@user && @user.confirmed_at && !@review}
          for={@form}
          id="login_form"
          class="ix-auth-card"
          phx-submit="submit"
          phx-mounted={JS.focus_first()}
          action={~p"/users/log-in"}
          phx-trigger-action={@trigger_submit}
        >
          <input type="hidden" name={@form[:token].name} value={@form[:token].value} />
          <input :if={@return_to} type="hidden" name="user[return_to]" value={@return_to} />
          <%= if @current_scope do %>
            <.button phx-disable-with="Logging in..." class="btn btn-primary w-full">
              Log in
            </.button>
          <% else %>
            <.button
              name={@form[:remember_me].name}
              value="true"
              phx-disable-with="Logging in..."
              class="btn btn-primary w-full"
            >
              Keep me logged in on this device
            </.button>
            <.button phx-disable-with="Logging in..." class="btn btn-primary btn-soft w-full mt-2">
              Log me in only this time
            </.button>
          <% end %>
        </.form>

        <.button
          :if={@review}
          type="button"
          id="decline-invitation"
          phx-click="decline"
          class="btn btn-ghost"
        >
          Decline invitation
        </.button>

        <p :if={@user && !@user.confirmed_at} class="alert alert-outline mt-8">
          Set your password in Account settings. Protected changes may also require an authenticator.
        </p>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def mount(%{"token" => token} = params, session, socket) do
    return_to =
      UserAuth.safe_return_to(params["return_to"]) ||
        UserAuth.safe_return_to(session["user_return_to"])

    socket =
      assign(socket,
        return_to: return_to,
        page_title: "Confirm sign-in",
        review: nil,
        proof: token
      )

    case Accounts.magic_link_review(token) do
      {:ok, {user, review}} ->
        form = to_form(%{"token" => token}, as: "user")

        # Only a connected browser already signed in as this confirmed account
        # can finish reauthentication automatically. Email previews remain reads.
        same_account? =
          match?(%{user: %{id: id}} when id == user.id, socket.assigns.current_scope)

        resume? =
          connected?(socket) && return_to != nil && same_account? && user.confirmed_at != nil &&
            is_nil(review)

        {:ok,
         assign(socket,
           user: user,
           review: review,
           form: form,
           trigger_submit: resume?,
           login_error: nil
         )}

      {:error, reason} when reason in [:admission_required, :credential_recovery_required] ->
        {:ok, assign(socket, user: nil, form: nil, trigger_submit: false, login_error: reason)}

      {:error, :not_found} ->
        {:ok,
         socket
         |> put_flash(:error, "Magic link is invalid or it has expired.")
         |> push_navigate(to: UserAuth.login_path(return_to))}
    end
  end

  @impl true
  def handle_event("decline", _params, socket) do
    message =
      case Accounts.login_user_by_magic_link(socket.assigns.proof, :decline) do
        {:ok, :declined} -> "Invitation declined. No access was granted."
        _ -> "This invitation is no longer available."
      end

    {:noreply, socket |> put_flash(:info, message) |> push_navigate(to: ~p"/users/log-in")}
  end

  def handle_event("submit", %{"user" => params}, socket) when is_map(params) do
    {:noreply, assign(socket, form: to_form(params, as: "user"), trigger_submit: true)}
  end

  def handle_event("submit", _params, socket), do: {:noreply, socket}
end
