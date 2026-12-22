defmodule Ixway.Routing.TariffWorker do
  @moduledoc "Poll configured tariff sources every five minutes, off the inference path."
  use Oban.Worker, queue: :default, max_attempts: 2, unique: [period: 240]
  alias Ixway.Routing.Tariffs
  @impl true
  def perform(%Oban.Job{}) do
    results = Tariffs.refresh()

    if Enum.any?(results, fn {_, result} -> not match?({:ok, _}, result) end),
      do: {:error, :tariff_import_failed},
      else: :ok
  end
end
