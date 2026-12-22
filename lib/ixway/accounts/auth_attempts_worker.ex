defmodule Ixway.Accounts.AuthAttemptsWorker do
  @moduledoc "Bounded cleanup of expired authentication budgets."
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 60]

  alias Ixway.Accounts.AuthAttempts

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: AuthAttempts.prune()
end
