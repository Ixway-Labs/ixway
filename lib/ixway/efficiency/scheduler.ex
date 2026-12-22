defmodule Ixway.Efficiency.Scheduler do
  @moduledoc "Hourly new-work dispatch and nightly retained-window refresh, coordinated by PostgreSQL."
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [
      period: 120,
      fields: [:worker, :args],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  alias Ixway.Efficiency.Scans

  @impl Oban.Worker
  def timeout(_job), do: 60_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    mode = Map.get(args, "mode", "incremental")

    case Scans.dispatch(mode, args["after_id"]) do
      nil ->
        :ok

      next ->
        %{"mode" => mode, "after_id" => next} |> new() |> Oban.insert!()
        :ok
    end
  end
end
