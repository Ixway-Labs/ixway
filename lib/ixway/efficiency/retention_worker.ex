defmodule Ixway.Efficiency.RetentionWorker do
  @moduledoc """
  Independent daily cleanup with bounded continuation. A busy observation sweep
  cannot consume this job's budget; batches that fill the cleanup cap snooze and
  continue, rather than limiting a growing recurring history to 100 deletions/day.
  """
  use Oban.Worker,
    queue: :efficiency,
    max_attempts: 3,
    unique: [
      period: :infinity,
      fields: [:worker],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  alias Ixway.Efficiency.Retention

  @impl Oban.Worker
  def timeout(_job), do: 10_000

  @impl Oban.Worker
  def perform(_job) do
    case Retention.sweep(DateTime.utc_now(), raise_on_error: true) do
      count when count >= 100 -> {:snooze, 5}
      _ -> :ok
    end
  end
end
