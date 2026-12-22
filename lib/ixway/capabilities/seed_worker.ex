defmodule Ixway.Capabilities.SeedWorker do
  @moduledoc """
  Re-fetches one benchmark source and rebuilds the projection, in the
  serving cluster rather than in a second Mix VM.

  Enqueued only by an operator on Gateway › Providers & Models — there is
  no schedule, so a deployment contacts a publisher only when asked. Refresh
  queues one per enabled source (`Ixway.Capabilities.refresh_enabled/0`).
  Confirming a proposed name match queues its source: a `proposed_fuzzy`
  label wrote no score rows, so the confirmation counts only after the source
  is ingested again (see `Ixway.Capabilities.alias/4`). The ingest reads the operator's mapping
  first, so the re-fetch writes the label's rows under the confirmed model.

  It fetches whatever the source publishes now, which is also how a source
  picks up models released since its last seed. A source the operator has
  not enabled is still ingested — inert, as `mix ixway.capabilities.seed`
  stores it — and contributes nothing until enabled.

  One job per source at a time; a second confirmation while one is pending
  joins it.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: :infinity, keys: [:source], states: :incomplete]

  alias Ixway.Capabilities

  @doc "Enqueues a re-fetch of `source`."
  @spec enqueue(source :: String.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(source) when is_binary(source),
    do: %{"source" => source} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"source" => source}}) do
    with {:ok, _summary} <- Capabilities.seed(source, fetch: true),
         {:ok, _counts} <- Capabilities.rebuild() do
      Phoenix.PubSub.broadcast(Ixway.PubSub, Capabilities.topic(), {Capabilities, :refresh})
    end
  end
end
