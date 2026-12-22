defmodule Ixway.Accounts.DataExportExpiryWorker do
  @moduledoc "Removes expired account export pages in bounded batches."
  use Oban.Worker, queue: :default, max_attempts: 3

  alias Ixway.Accounts.DataExport

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    DataExport.prune_expired()
    :ok
  end
end
