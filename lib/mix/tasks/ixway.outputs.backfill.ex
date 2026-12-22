defmodule Mix.Tasks.Ixway.Outputs.Backfill do
  @shortdoc "Derives outputs (ADR-0067) over sessions already accreted"
  @moduledoc """
  The outputs entity's repair path. Outputs are derived at accretion from
  the moment the layer exists; sessions accreted before it have `tool_calls`
  and content but no `outputs` rows until this runs. Run once after the
  `create_outputs` migration, and again after any `--reset-accretion`
  reingest that predates the hook — a plain reingest re-anchors on its own.

      mix ixway.outputs.backfill                 # every session with tool calls
      mix ixway.outputs.backfill --session <id>  # one derived session
      mix ixway.outputs.backfill --since 2026-08-01
      mix ixway.outputs.backfill --dry-run       # count the sessions, derive nothing

  Idempotent: `Ixway.Observe.Outputs.derive/2` upserts on the output's
  locator identity and on the attribution's `(session, tool_use_id, role)`,
  so running it twice leaves the same rows. It derives in-process, session
  by session, and needs no queue.

  ## One Oban node, not two

  Like every dev-env Mix task this would be a second Oban node while it
  runs (AGENTS.md): it would start the configured queues, grab jobs it
  never meant to run, and leave them `executing` on exit. It therefore
  switches the queues off before starting the app, the way
  `mix ixway.cache_truth` does. Prefer running it against a quiesced
  deployment all the same.
  """

  use Mix.Task

  import Ecto.Query

  alias Ixway.Observe.{Outputs, ToolCall}
  alias Ixway.Repo

  @switches [session: :string, since: :string, dry_run: :boolean]

  @impl Mix.Task
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: @switches)

    oban = Application.get_env(:ixway, Oban, [])
    Application.put_env(:ixway, Oban, Keyword.put(oban, :queues, false))
    Mix.Task.run("app.start")

    sessions = opts |> scope() |> Repo.all()

    if opts[:dry_run] do
      Mix.shell().info("#{length(sessions)} session(s) would be derived")
    else
      minted =
        Enum.reduce(sessions, 0, fn session_id, acc ->
          {:ok, count} = Outputs.derive(session_id, :all)
          acc + count
        end)

      Mix.shell().info(
        "derived outputs over #{length(sessions)} session(s); #{minted} candidate(s) written or re-anchored"
      )
    end
  end

  defp scope(opts) do
    base =
      from t in ToolCall,
        where: not is_nil(t.result_message_id),
        distinct: true,
        select: type(t.session_id, Ecto.UUID)

    cond do
      session = opts[:session] ->
        from t in base, where: t.session_id == ^session

      since = opts[:since] ->
        {:ok, date} = Date.from_iso8601(since)
        from t in base, where: t.inserted_at >= ^DateTime.new!(date, ~T[00:00:00])

      true ->
        base
    end
  end
end
