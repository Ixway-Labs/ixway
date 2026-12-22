defmodule Mix.Tasks.Ixway.SystemOne.Probe do
  @moduledoc """
  Runs two explicit paid endpoint contract checks and prints a credential-free artifact.

      mix ixway.system_one.probe --profile local-judge --evaluate

  Each check uses the configured pin, ReqLLM, durable claim, reservation and ledger.
  This does not qualify routing quality, model weights or hardware performance.
  Use an isolated checkout when a dev server shares the build directory.
  """
  alias Ixway.Routing.Intelligence.EndpointProbe
  use Mix.Task
  @shortdoc "Explicit paid System One endpoint checks"
  @impl true
  def run(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args, strict: [profile: :string, evaluate: :boolean])

    unless rest == [] and invalid == [] and is_binary(opts[:profile]) and opts[:evaluate],
      do: Mix.raise("Supply --profile NAME --evaluate to authorize two paid checks")

    Application.load(:ixway)
    oban = Application.get_env(:ixway, Oban, []) |> Keyword.merge(queues: false, plugins: false)
    Application.put_env(:ixway, Oban, oban)
    Mix.Task.run("app.start")

    case EndpointProbe.run(opts[:profile], evaluate: true) do
      {:ok, report} -> Mix.shell().info(Jason.encode!(report, pretty: true))
      {:error, reason} -> Mix.raise("Probe refused: #{reason}")
    end
  end
end
