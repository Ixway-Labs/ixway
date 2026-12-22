defmodule Mix.Tasks.Ixway.Accounts.Recover do
  @shortdoc "Recovers owner access from a trusted deployment shell with audit"
  @moduledoc """
  Requires trusted deployment-shell access and records the supplied recovery
  reason. The explicit `--reset-mfa` option recovers a lost factor and revokes
  every account session. The account must enroll a new factor before privileged work.

      mix ixway.accounts.recover owner@example.com --reason "Lost owner account access"
  """
  use Mix.Task
  alias Ixway.Access
  alias Ixway.Accounts.Admission

  @impl true
  def run(args) do
    {opts, args, invalid} =
      OptionParser.parse(args, strict: [reason: :string, reset_mfa: :boolean])

    with [email] <- args, [] <- invalid, reason when is_binary(reason) <- opts[:reason] do
      Mix.Task.run("app.start")

      case Access.recover_owner(email, reason) do
        {:ok, user} ->
          finish_recovery(user, reason, opts[:reset_mfa])

        {:error, error} ->
          Mix.raise("Owner recovery refused: #{inspect(error)}")
      end
    else
      _ -> Mix.raise("Usage: mix ixway.accounts.recover EMAIL --reason REASON [--reset-mfa]")
    end
  end

  defp finish_recovery(user, reason, true) do
    case Admission.reset_mfa(user.email, reason) do
      {:ok, _} ->
        Mix.shell().info(
          "Owner access restored for #{user.email}; sign in and enroll a new authenticator."
        )

      {:error, error} ->
        Mix.raise("Factor recovery refused: #{inspect(error)}")
    end
  end

  defp finish_recovery(user, _reason, _reset),
    do:
      Mix.shell().info("Owner access restored for #{user.email}; existing MFA remains required.")
end
