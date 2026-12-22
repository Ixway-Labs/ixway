defmodule Ixway.Observe.RepinWorker do
  @moduledoc """
  Restores `count_tokens` pins that a re-derive removed (ADR-0028, ADR-0078).

  Attribution is replace-on-derive, so any re-derivation deletes a request's
  pins while the memo that stops the component being measured again survives.
  `Ixway.Observe.Enrich.repin/1` puts them back from the memo, spending no API
  budget and needing no configured backend.

  That used to be an operator's job — `mix ixway.enrich --repin` after a
  reingest — which was tenable while re-derivation only happened when someone
  asked for it. `Ixway.Observe.TokenizeWorker` now re-derives on its own
  (ADR-0078), so a pass that repairs the pins has to run on its own too, or
  the tier that measures tokens *exactly* would be quietly dismantled by the
  tier that estimates them.

  On the cron twenty minutes behind the counting pass rather than chained to
  it: the re-derives it repairs are Oban jobs that have to run first, and a
  bounded batch of them clears in far less than that. Being early is harmless
  — there is simply less to re-pin, and the next hour takes the rest.
  """

  use Oban.Worker, queue: :derive, max_attempts: 3

  require Logger

  alias Ixway.Observe.Enrich

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    limit = args["limit"] || 500

    case Enrich.repin(limit) do
      %{pinned: 0} -> :ok
      %{pinned: pinned, skipped: skipped} -> log(pinned, skipped)
    end
  end

  defp log(pinned, skipped) do
    Logger.info("ixway: re-pinned #{pinned} measurement(s), #{skipped} skipped")
    :ok
  end
end
