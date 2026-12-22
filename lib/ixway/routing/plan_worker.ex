defmodule Ixway.Routing.PlanWorker do
  @moduledoc "Recompile economic plans off-path; repeated triggers coalesce."
  use Oban.Worker, queue: :default, max_attempts: 2, unique: [period: 30]
  alias Ixway.Routing.Planner
  @impl true
  def perform(%Oban.Job{}) do
    Planner.rebuild()
    :ok
  end
end
