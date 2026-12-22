defmodule IxwayWeb.UserLive.Registration do
  @moduledoc "Reviews invitations and accepts account details for a new member."

  use IxwayWeb, :live_view

  require Logger

  alias Ixway.Accounts
  alias Ixway.Accounts.Admission

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :externally_managed, Ixway.ManagedPolicy.managed?())

    ~H"""
    <Layouts.app
      shell={IxwayWeb.NavState.shell(@current_scope)}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
    >
      <div class="ix-auth mx-auto">
        <div class="text-center">
          <.header>
            Accept your invitation
            <:subtitle :if={!@current_scope}>
              Already registered?
              <.link
                navigate={~p"/users/log-in"}
                class="font-semibold text-primary-text hover:underline"
              >
                Log in
              </.link>
              and reopen your private invitation to review it.
            </:subtitle>
          </.header>
        </div>

        <%= if @current_scope && !@externally_managed do %>
          <%= if @review do %>
            <IxwayWeb.UserLive.Confirmation.invitation_review review={@review} />
            <div class="ix-auth-card flex flex-wrap gap-2">
              <.button id="accept-invitation" type="button" phx-click="accept" class="btn btn-primary">Accept invitation</.button>
              <.button id="decline-invitation" type="button" phx-click="decline" class="btn btn-ghost">Decline invitation</.button>
            </div>
          <% else %>
            <p class="ix-auth-card">
              This invitation is unavailable for your signed-in account. Ask the sender for a current link.
            </p>
          <% end %>
        <% end %>
        <.form
          :if={!@externally_managed && !@current_scope}
          for={@form}
          id="registration_form"
          phx-submit="save"
          phx-change="validate"
          class="ix-auth-card"
        >
          <.input
            field={@form[:invitation_token]}
            type="text"
            label="Invitation token"
            autocomplete="off"
            required
          />
          <.input
            field={@form[:email]}
            type="email"
            label="Email"
            autocomplete="username"
            spellcheck="false"
            required
            phx-mounted={JS.focus()}
          />

          <.button phx-disable-with="Creating account..." class="btn btn-primary w-full">
            Verify email to review invitation
          </.button>
        </.form>
        <p :if={@externally_managed} id="registration-external-management" class="text-sm text-muted">
          Ask your organization for access, then sign in with your identity provider.
        </p>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def mount(
        %{"invitation" => token},
        _session,
        %{assigns: %{current_scope: %{user: user}}} = socket
      )
      when not is_nil(user) do
    review =
      case Admission.preview_invitation(socket.assigns.current_scope, token) do
        {:ok, review} -> review
        _ -> nil
      end

    {:ok,
     assign(socket, page_title: "Review invitation", review: review, invitation_token: token)}
  end

  def mount(_params, _session, %{assigns: %{current_scope: %{user: user}}} = socket)
      when not is_nil(user) do
    {:ok, redirect(socket, to: IxwayWeb.UserAuth.signed_in_path(socket))}
  end

  def mount(params, _session, socket) do
    form =
      to_form(%{"email" => "", "invitation_token" => Map.get(params, "invitation", "")},
        as: "user"
      )

    {:ok,
     assign(socket,
       page_title: "Accept invitation",
       form: form,
       auth_source: auth_source(socket)
     ), temporary_assigns: [form: nil]}
  end

  @impl true
  def handle_event(
        decision,
        _params,
        %{assigns: %{invitation_token: token, review: review}} = socket
      )
      when decision in ["accept", "decline"] and not is_nil(review) do
    scope = socket.assigns.current_scope

    result =
      case decision do
        "accept" -> Admission.accept_invitation(scope, token)
        "decline" -> Admission.decline_invitation(scope, token)
      end

    case result do
      {:ok, _} ->
        message =
          if decision == "accept", do: "Invitation accepted.", else: "Invitation declined."

        {:noreply, socket |> put_flash(:info, message) |> push_navigate(to: "/workspace")}

      _ ->
        {:noreply,
         socket
         |> assign(:review, nil)
         |> put_flash(:error, "This invitation is no longer available.")}
    end
  end

  def handle_event(decision, _, socket) when decision in ["accept", "decline"],
    do: {:noreply, socket}

  def handle_event(event, _, %{assigns: %{current_scope: %{user: _}}} = socket)
      when event in ["save", "validate"],
      do: {:noreply, socket}

  def handle_event("save", %{"user" => user_params}, socket) when is_map(user_params) do
    result =
      if Accounts.AuthAttempts.allow?(:source, {:registration, socket.assigns.auth_source}),
        do: Accounts.register_user(user_params),
        else: {:error, :invitation_required}

    case result do
      {:ok, user} ->
        # The account row is already committed, so a delivery failure must not
        # crash this process: the old `{:ok, _} =` match took the LiveView down
        # and left the person with an account they could never log into. A
        # failure lands them on the login page knowing what happened, because
        # from there the link can be re-requested once the mailer is fixed.
        case Accounts.deliver_login_instructions(user, &url(~p"/users/log-in/#{&1}"),
               source: socket.assigns.auth_source
             ) do
          {:ok, _email} ->
            {:noreply,
             socket
             |> put_flash(:info, delivered_message(user))
             |> push_navigate(to: ~p"/users/log-in")}

          {:error, _reason} ->
            Logger.error("could not send the login email")

            {:noreply,
             socket
             |> put_flash(
               :error,
               "Your account remains pending. The login link could not be sent. " <>
                 "Please retry from the login page; repeated requests may need " <>
                 "to wait fifteen minutes."
             )
             |> push_navigate(to: ~p"/users/log-in")}
        end

      {:error, %Ecto.Changeset{} = changeset} ->
        if email_taken?(changeset) do
          {:noreply,
           put_flash(socket, :error, "An active invitation for this email is required.")}
        else
          {:noreply, assign_form(socket, changeset)}
        end

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "An active invitation for this email is required.")}
    end
  end

  def handle_event("validate", %{"user" => user_params}, socket) when is_map(user_params) do
    changeset = Accounts.change_user_email(%Accounts.User{}, user_params, validate_unique: false)
    {:noreply, assign_form(socket, Map.put(changeset, :action, :validate))}
  end

  def handle_event(event, _params, socket) when event in ["save", "validate"] do
    {:noreply, put_flash(socket, :error, "An active invitation for this email is required.")}
  end

  defp email_taken?(changeset) do
    Enum.any?(Keyword.get_values(changeset.errors, :email), fn {message, _} ->
      message == "has already been taken"
    end)
  end

  # Under a non-delivering adapter no email is coming, and telling somebody
  # to go check their inbox is the one instruction guaranteed to strand them.
  # In development the browser mailbox preview is available. The default
  # without a mail provider uses a release-shell operator mailbox.
  defp delivered_message(user) do
    case Application.get_env(:ixway, Ixway.Mailer)[:adapter] do
      Ixway.Mailer.OperatorMailbox ->
        "Your account was created. Ask the operator for the sign-in link from the private mailbox."

      Swoosh.Adapters.Local ->
        "Your account was created. This instance keeps email in a local mailbox " <>
          "instead of sending it — open /dev/mailbox for your login link."

      _delivering ->
        "An email was sent to #{user.email}, please access it to confirm your account."
    end
  end

  defp assign_form(socket, %Ecto.Changeset{} = changeset) do
    form = to_form(changeset, as: "user")
    assign(socket, form: form)
  end

  defp auth_source(socket),
    do: IxwayWeb.AuthSource.for_socket(socket)
end
