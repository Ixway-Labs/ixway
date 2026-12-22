defmodule Ixway.Admin.PlanExpiryWorker do
  @moduledoc """
  Marks overdue control-MCP plans expired (ADR-0281 decision 5), one bounded
  batch per run. Readers already treat an overdue proposed plan as expired,
  so a late run changes nothing a person sees.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 60]

  alias Ixway.Admin.Plans

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    Plans.expire_due(DateTime.utc_now())
    :ok
  end
end
