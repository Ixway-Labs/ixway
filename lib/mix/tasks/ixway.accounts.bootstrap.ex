defmodule Mix.Tasks.Ixway.Accounts.Bootstrap do
  @shortdoc "Installs the deployment's first owner once"
  @moduledoc """
  Installs the first owner from a trusted deployment shell. Existing accounts are
  pending after the access migration. Public enrollment never grants ownership.

      mix ixway.accounts.bootstrap owner@example.com

  This closes bootstrap permanently. The owner then logs in and enrolls MFA at
  `/users/security` before privileged commands. Subsequent owner admission uses
  invitations. After loss of all owners, `Ixway.Release.recover_owner/3` restores
  access from the release shell.
  """
  use Mix.Task

  @impl true
  def run([email]) do
    Mix.Task.run("app.start")

    case Ixway.Access.bootstrap_owner(email) do
      {:ok, user} ->
        Mix.shell().info(
          "Owner #{user.email} installed. Sign in and enroll MFA at /users/security."
        )

      {:error, reason} ->
        Mix.raise("Owner bootstrap refused: #{inspect(reason)}")
    end
  end

  def run(_), do: Mix.raise("Usage: mix ixway.accounts.bootstrap EMAIL")
end
