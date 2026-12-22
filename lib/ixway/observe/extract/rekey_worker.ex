defmodule Ixway.Observe.Extract.RekeyWorker do
  @moduledoc """
  The hourly sweep that re-keys session labels taken under an older digest
  format (`Ixway.Observe.Extract.rekey_stale_formats/1`).

  The session tier labels a session when it settles, and a quiet session
  never settles again. So when `SessionDigest.version/0` or a taxonomy
  version moves, every older anchor goes stale at once and nothing returns
  to it: an early deployment to take the v1→v2 digest change kept 310 stale
  sessions until an operator ran `mix ixway.extract --sessions` by hand.

  On the `:extract` queue so it runs on the nodes that label, where the
  extraction configuration lives; it does nothing on a node with the session
  tier off or no backend. One bounded batch per run — the queue is
  single-slot, and each job may cost a backend call — so a large backlog
  drains over several hours instead of flooding the queue. Unique while
  incomplete, so a queue busy enough to delay a run does not stack copies.
  """

  use Oban.Worker,
    queue: :extract,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  require Logger

  alias Ixway.Observe.Extract

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    case Extract.rekey_stale_formats(args["limit"] || Extract.rekey_batch()) do
      0 ->
        :ok

      enqueued ->
        Logger.info("ixway: re-keying #{enqueued} session label(s) from an older digest format")
        :ok
    end
  end
end
