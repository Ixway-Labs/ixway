defmodule Ixway.Operator.OperationWorker do
  @moduledoc "Executes one allowlisted operator operation outside the LiveView process."
  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: :infinity, fields: [:args]]

  alias Ixway.Operator.Operations

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"operation_id" => operation_id}}) do
    Operations.perform(operation_id)
  end
end
