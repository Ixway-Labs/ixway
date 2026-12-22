defmodule Mix.Tasks.Ixway.Org.Backfill do
  @shortdoc "Backfills session identity columns, seeds a principal per key, rebuilds spend rollups"

  @moduledoc """
  The org model's repair path. Run once after the
  `create_org_model` migration, and again whenever history needs
  re-deriving — after a reingest, or after restoring from backup.

      mix ixway.org.backfill
      mix ixway.org.backfill --skip-rollups   # sessions and principals only

  What it does, idempotently: writes `sessions.account_uuid`, `device_id`,
  `asserted_user` and `harness` from the first request of each session;
  gives every virtual key and every seen application name a principal;
  rebuilds `spend_rollups` so the `identity` dimension — now
  `key|account|user|application` — covers the whole ledger. The rollup rebuild is one full-table
  aggregate, the same cost as `mix ixway.rollups.rebuild`.

  Like every dev-env Mix task this is a second Oban node while it runs
  (AGENTS.md); prefer `MIX_ENV=test` or a quiesced deployment.
  """

  use Mix.Task

  alias Ixway.Org.Backfill

  @requirements ["app.start"]

  @impl Mix.Task
  def run(args) do
    {opts, _rest, _invalid} = OptionParser.parse(args, strict: [skip_rollups: :boolean])

    %{sessions: sessions} = Backfill.run(skip_rollups: opts[:skip_rollups] == true)

    Mix.shell().info(
      "#{sessions} session(s) rewritten with account, device, asserted user and harness"
    )

    Mix.shell().info("every virtual key and every seen application has a principal")

    unless opts[:skip_rollups],
      do: Mix.shell().info("spend rollups rebuilt; the identity dimension covers the ledger")
  end
end
