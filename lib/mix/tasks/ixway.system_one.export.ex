defmodule Mix.Tasks.Ixway.SystemOne.Export do
  @moduledoc """
  Exports a frozen dataset or a current campaign report without making inference calls.

      mix ixway.system_one.export --dataset UUID
      mix ixway.system_one.export --campaign UUID

  Dataset exports retain partitions, labels, evidence references and probabilities;
  prompt prose and credentials are absent. Campaign reports disclose their rolling
  window, evidence gates and sampling limits. Queues and cron plugins stay off.
  """
  use Mix.Task
  alias Ixway.Repo
  alias Ixway.Routing.Intelligence.{Campaign, CampaignReport, Campaigns, Qualification}
  @shortdoc "Export System One evaluation evidence"

  @impl true
  def run(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args, strict: [dataset: :string, campaign: :string])

    unless rest == [] and invalid == [] and length(opts) == 1,
      do: Mix.raise("Supply exactly one --dataset UUID or --campaign UUID")

    [{kind, value}] = opts

    id =
      case Ecto.UUID.cast(value) do
        {:ok, id} -> id
        _ -> Mix.raise("Invalid UUID")
      end

    Application.load(:ixway)
    oban = Application.get_env(:ixway, Oban, []) |> Keyword.merge(queues: false, plugins: false)
    Application.put_env(:ixway, Oban, oban)
    Mix.Task.run("app.start")
    Mix.shell().info(Jason.encode!(artifact(kind, id), pretty: true))
  end

  defp artifact(:dataset, id) do
    case Qualification.export(id) do
      {:ok, report} -> report
      _ -> Mix.raise("Dataset not found")
    end
  end

  defp artifact(:campaign, id) do
    campaign = Repo.get(Campaign, id) || Mix.raise("Campaign not found")

    %{
      format: "ixway.system_one.campaign@1",
      campaign: Map.take(campaign, [:id, :intent, :phase, :revision, :config, :stop_reason]),
      report: CampaignReport.run(campaign),
      qualification: Qualification.for_campaign(campaign),
      events: Enum.map(Campaigns.events(id), &Map.take(&1, [:action, :evidence, :inserted_at]))
    }
  end
end
