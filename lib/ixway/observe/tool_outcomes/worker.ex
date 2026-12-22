defmodule Ixway.Observe.ToolOutcomes.Worker do
  @moduledoc """
  Places a project's reported tool outcomes in their span trees
  (`Ixway.Observe.ToolOutcomes.resolve/1`).

  Spans and logs are exported on separate schedules, so an outcome can arrive
  before the spans that place it. A run that leaves outcomes unplaced looks
  again in 30 seconds, for at most 20 rounds. After that the outcome stays
  unplaced and its call unknown, until the next batch from the project
  starts another run. A placed outcome needs nothing further from this
  worker: the calls it names are re-derived when their thread is accreted,
  whichever comes second.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    # Waiting jobs only: a running one must be able to schedule its next round.
    unique: [period: 60, fields: [:args], keys: [:project_id], states: [:available, :scheduled]]

  alias Ixway.Observe.ToolOutcomes

  @rounds 20
  @interval 30

  @doc "Schedules a run for the project unless one is already waiting."
  @spec schedule(project_id :: Ecto.UUID.t()) :: :ok
  def schedule(project_id) do
    %{"project_id" => project_id, "round" => 0} |> new() |> Oban.insert()
    :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"project_id" => project_id} = args}) do
    round = Map.get(args, "round", 0)
    %{pending: pending} = ToolOutcomes.resolve(project_id)

    if pending > 0 and round < @rounds do
      %{"project_id" => project_id, "round" => round + 1}
      |> new(schedule_in: @interval)
      |> Oban.insert()
    end

    :ok
  end
end
