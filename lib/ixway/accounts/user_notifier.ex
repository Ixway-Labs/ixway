defmodule Ixway.Accounts.UserNotifier do
  @moduledoc """
  Transactional email for account lifecycle events: confirmation, login
  instructions, email changes and password updates.
  """

  import Swoosh.Email

  alias Ixway.Accounts.User
  alias Ixway.Mailer
  alias Ixway.Operator.MailerConfig

  # Delivers the email using the application mailer.
  defp deliver(recipient, subject, body, config \\ []) do
    email =
      new()
      |> to(recipient)
      |> from(from_address())
      |> subject(subject)
      |> text_body(body)

    with {:ok, _metadata} <- Mailer.deliver(email, config) do
      {:ok, email}
    end
  end

  # Set from MAILER_FROM in config/runtime.exs when a real provider is
  # configured — providers refuse senders they have not verified, so there is
  # no default that could work. The fallback only ever appears in dev's
  # local mailboxes, where nothing checks it.
  defp from_address do
    Application.get_env(:ixway, :mailer_from, {"Ixway", "ixway@localhost"})
  end

  @doc """
  Deliver instructions to update a user email.
  """
  @spec deliver_update_email_instructions(user :: User.t(), url :: String.t()) ::
          {:ok, Swoosh.Email.t()} | {:error, term()}
  def deliver_update_email_instructions(user, url) do
    deliver(user.email, "Update email instructions", """

    ==============================

    Hi #{user.email},

    You can change your email by visiting the URL below:

    #{url}

    If you didn't request this change, please ignore this.

    ==============================
    """)
  end

  @doc """
  Tells the previous address that the account's email changed, so a change
  made from a hijacked session does not go unnoticed.
  """
  @spec deliver_email_changed_notice(previous_email :: String.t(), user :: User.t()) ::
          {:ok, Swoosh.Email.t()} | {:error, term()}
  def deliver_email_changed_notice(previous_email, user) do
    deliver(previous_email, "Your Ixway email address was changed", """

    ==============================

    Hi #{previous_email},

    The email address of your Ixway account was changed to #{user.email}.
    Sign-in links and account messages now go there.

    If you did not make this change, contact your Ixway administrator now.

    ==============================
    """)
  end

  @doc "An informational notice to the account address, with no credential or action link."
  @spec deliver_password_changed_notice(address :: String.t()) :: :ok | {:error, :delivery_failed}
  def deliver_password_changed_notice(address) do
    config = Application.get_env(:ixway, Ixway.Mailer, [])
    # The shell mailbox holds one message per person. A notice must yield to an
    # outstanding credential even if new mail arrives while the change commits.
    config =
      if config[:adapter] == Ixway.Mailer.OperatorMailbox,
        do: Keyword.put(config, :preserve_existing, true),
        else: config

    body = """
    Your local Ixway password was updated and previous sign-in sessions have ended.
    If you did not make this change, contact your deployment operator.
    """

    result = deliver(address, "Your Ixway password changed", body, config)

    case result do
      {:ok, _email} -> :ok
      _ -> {:error, :delivery_failed}
    end
  rescue
    _ -> {:error, :delivery_failed}
  end

  @doc "Offers direct invitation delivery only when this deployment routes mail to recipients."
  @spec invitation_delivery?() :: boolean()
  def invitation_delivery? do
    external_adapter?(Application.get_env(:ixway, Ixway.Mailer, []))
  end

  defp external_adapter?(config), do: MailerConfig.external_delivery?(config[:adapter])

  @doc "Hands off a new invitation after commit. A provider receipt only confirms submission."
  @spec deliver_invitation(address :: String.t(), url :: String.t()) ::
          :accepted | :manual | :failed
  def deliver_invitation(address, url) do
    config = Application.get_env(:ixway, Ixway.Mailer, [])

    body = """
    You have been invited to this Ixway installation. Open your private link to review the access offered.

    #{url}

    The link is valid for seven days unless withdrawn. Only its intended recipient can accept it.
    """

    with true <- external_adapter?(config),
         {:ok, _email} <- deliver(address, "Invitation to Ixway", body, config) do
      :accepted
    else
      false -> :manual
      _ -> :failed
    end
  rescue
    _ -> :failed
  end

  @doc """
  Deliver instructions to log in with a magic link.
  """
  @spec deliver_login_instructions(user :: User.t(), url :: String.t()) ::
          {:ok, Swoosh.Email.t()} | {:error, term()}
  def deliver_login_instructions(user, url) do
    case user do
      %User{confirmed_at: nil} -> deliver_confirmation_instructions(user, url)
      _ -> deliver_magic_link_instructions(user, url)
    end
  end

  defp deliver_magic_link_instructions(user, url) do
    deliver(user.email, "Log in instructions", """

    ==============================

    Hi #{user.email},

    You can log into your account by visiting the URL below:

    #{url}

    If you didn't request this email, please ignore this.

    ==============================
    """)
  end

  defp deliver_confirmation_instructions(user, url) do
    deliver(user.email, "Confirmation instructions", """

    ==============================

    Hi #{user.email},

    You can confirm your account by visiting the URL below:

    #{url}

    If you didn't create an account with us, please ignore this.

    ==============================
    """)
  end
end
