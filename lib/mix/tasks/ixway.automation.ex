defmodule Mix.Tasks.Ixway.Automation do
  @shortdoc "Provision or revoke an expiring named administration identity"
  @moduledoc """
  Run on the deployment operator's trusted host. Prints a new token once.

      mix ixway.automation create --name reports --actions query_read,aggregate_read --projects UUID --expires FUTURE_UTC_TIME
      mix ixway.automation revoke --id UUID --revision 1

  `--global` grants deployment-wide scope and requires explicit actions.
  """
  use Mix.Task

  @impl true
  def run(args) do
    Mix.Task.run("app.start")

    {opts, commands, invalid} =
      OptionParser.parse(args,
        strict: [
          name: :string,
          actions: :string,
          projects: :string,
          expires: :string,
          global: :boolean,
          id: :string,
          revision: :integer
        ]
      )

    if invalid != [], do: Mix.raise("Invalid options.")

    dispatch(commands, opts)
  end

  defp dispatch(["create"], opts) do
    with {:ok, expires, _} <- DateTime.from_iso8601(opts[:expires] || ""),
         {:ok, row, token} <-
           Ixway.Automation.provision(
             opts[:name],
             String.split(opts[:actions] || "", ",", trim: true),
             String.split(opts[:projects] || "", ",", trim: true),
             expires,
             global: opts[:global] || false
           ) do
      Mix.shell().info("Identity #{row.id}; save this token now: #{token}")
    else
      _ ->
        Mix.raise(
          "Could not provision identity. Supply name, explicit actions, projects or --global, and future ISO-8601 expiry."
        )
    end
  end

  defp dispatch(["revoke"], opts) do
    case Ixway.Automation.revoke(opts[:id], opts[:revision]) do
      {:ok, _} -> Mix.shell().info("Identity revoked.")
      _ -> Mix.raise("Could not revoke identity; verify id and revision.")
    end
  end

  defp dispatch(_commands, _opts),
    do: Mix.raise("Use create or revoke. See mix help ixway.automation.")
end
