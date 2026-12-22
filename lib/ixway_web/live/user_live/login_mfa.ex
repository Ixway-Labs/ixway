defmodule IxwayWeb.UserLive.LoginMFA do
  @moduledoc "Second step for a local sign-in with an enrolled authenticator."
  use IxwayWeb, :live_view

  @impl true
  def mount(_params, %{"login_mfa" => %{"token" => _}} = session, socket) do
    {:ok,
     assign(socket,
       page_title: "Verify your sign-in",
       restart: IxwayWeb.UserAuth.login_path(session["user_return_to"])
     )}
  end

  def mount(_params, _session, socket), do: {:ok, redirect(socket, to: ~p"/users/log-in")}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={IxwayWeb.NavState.shell(@current_scope)}
      flash={@flash}
      current_scope={@current_scope}
    >
      <div class="ix-auth mx-auto">
        <.header>Verify your sign-in</.header>
        <.form
          for={%{}}
          as={:user}
          id="login-mfa-form"
          action={~p"/users/log-in/authenticator"}
          class="ix-auth-card"
        >
          <.input
            name="user[totp_code]"
            id="login-mfa-code"
            value=""
            label="Authenticator code"
            autocomplete="one-time-code"
            inputmode="numeric"
            pattern="[0-9]{6}"
            maxlength="6"
            required
            phx-mounted={JS.focus()}
          />
          <.button class="btn btn-primary w-full">Verify and log in</.button>
        </.form>
        <p class="text-sm text-muted">
          Lost your authenticator? Contact your deployment operator to verify your identity and reset it.
        </p>
        <.link navigate={@restart} class="link">Back to login</.link>
      </div>
    </Layouts.app>
    """
  end
end
