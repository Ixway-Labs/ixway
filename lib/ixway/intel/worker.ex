defmodule Ixway.Intel.Worker do
  @moduledoc """
  The fingerprint worker: one job per turn on the `:intel` queue.

  Inherits `Ixway.Observe.Extract.Worker`'s loop discipline wholesale —
  memo first, backoff never loss, cancel only what cannot ever succeed —
  because the failure modes are the same shape. In particular:

  * An unconfigured node **snoozes**: intel being off is a fact about this
    node (a bare `mix` shell is a second Oban node with none of the
    `IXWAY_INTEL_*` environment), never about the job. Cancelling there would
    discard every queued job that node happened to claim.
  * An absent serving **snoozes**: `Embedder.Serving` maps the `:noproc`
    exit to `{:error, :serving_unavailable}`, and the serving being down —
    still fetching weights at first boot, or its node briefly gone — is a
    fact about the moment.
  * A deleted turn or a no-capture deployment's content-free turn cancels.

  Two slots (`intel: 2` in config) rather than extract's one: the work is a
  local `Nx.Serving` call, and the second in-flight job is what lets the
  serving form real batches.
  """

  use Oban.Worker,
    queue: :intel,
    max_attempts: 5,
    unique: [period: :infinity, states: :incomplete]

  alias Ixway.Intel

  @unavailable_snooze_seconds 60
  @unconfigured_snooze_seconds 60

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"turn_id" => turn_id}}) do
    case Intel.embedder() do
      :off -> {:snooze, @unconfigured_snooze_seconds}
      embedder -> fingerprint(turn_id, embedder)
    end
  end

  defp fingerprint(turn_id, embedder) do
    case Intel.fingerprint_turn(turn_id, embedder) do
      {:ok, _how} -> :ok
      {:error, :serving_unavailable} -> {:snooze, @unavailable_snooze_seconds}
      {:error, :not_found} -> {:cancel, :turn_missing}
      {:error, :content_unavailable} -> {:cancel, :content_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end
end
