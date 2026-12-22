defmodule Ixway.Latency.TrainWorker do
  @moduledoc "Nightly sliding-window retraining for learned latency prediction."

  use Oban.Worker, queue: :default, max_attempts: 2

  alias Ixway.Latency.Trainer

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    Trainer.train_all()
    :ok
  end
end
