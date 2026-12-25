defmodule Ixway.Efficiency.Scheduler do
  @moduledoc "Runs `Ixway.Efficiency.Dispatch` hourly for new requests and nightly for late ones, in pages of projects."
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [
      period: 120,
      fields: [:worker, :args],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  alias Ixway.Efficiency.Dispatch

  @impl Oban.Worker
  def timeout(_job), do: 60_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    mode = Map.get(args, "mode", "incremental")

    case Dispatch.run(mode, args["after_id"]) do
      nil ->
        :ok

      next ->
        %{"mode" => mode, "after_id" => next} |> new() |> Oban.insert!()
        :ok
    end
  end
end
