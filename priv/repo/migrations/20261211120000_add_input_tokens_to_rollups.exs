defmodule Ixway.Repo.Migrations.AddInputTokensToRollups do
  @moduledoc """
  Records **Input** in the hour rollups (`Ixway.Observe.InputTokens`), so
  Overview, Spend and People can state it the way the request rows do: the
  provider's raw `input_tokens` excludes cached tokens under Anthropic's
  accounting and includes them under OpenAI's, so its sum is not Input.

  `ledger_rollups` and `spend_rollups` gain `total_input_tokens` (uncached
  input plus cache reads plus cache writes), `uncached_input_tokens` and
  `cache_write_tokens`, each folded per request with the `Ixway.Pricing`
  discriminator. `ixq_spend` publishes the three, appended last because
  `CREATE OR REPLACE VIEW` may only append columns.

  The columns are nullable with no default, unlike the cost parts
  (`AddCostPartsToRollups`): `NULL` is the honest value for a bucket folded
  before the release that knows them, and the writer's additive upsert keeps
  it `NULL`, so a reader can tell an hour it never counted from one that
  counted zero and shows `—` instead of a partial total. Nothing is
  backfilled here, for the reason `AddRefusedToRollups` gives: a node still
  on the old release can settle rows mid-deploy. Run Settings → Operations →
  Rebuild rollups (or `mix ixway.rollups.rebuild`) once after upgrading.
  `mix ixway.audit`'s rollup conservation checks report the gap until then.

  `down` drops and re-creates `ixq_spend` at its previous shape
  (`20260929000203_secure_query_identity_and_project_snapshots`), since a
  replacement cannot remove a column, then drops the columns.
  """

  use Ecto.Migration

  @tables [:ledger_rollups, :spend_rollups]

  def up do
    for table <- @tables do
      alter table(table) do
        add :total_input_tokens, :bigint
        add :uncached_input_tokens, :bigint
        add :cache_write_tokens, :bigint
      end
    end

    execute("CREATE OR REPLACE VIEW ixq_spend AS " <> spend_select(true))
  end

  def down do
    execute("DROP VIEW ixq_spend")
    execute("CREATE VIEW ixq_spend AS " <> spend_select(false))

    for table <- @tables do
      alter table(table) do
        remove :total_input_tokens
        remove :uncached_input_tokens
        remove :cache_write_tokens
      end
    end
  end

  # `20260929000203_secure_query_identity_and_project_snapshots`' shape,
  # plus the three Input columns at the end.
  defp spend_select(input?) do
    """
    SELECT sr.bucket_start,
           sr.dimension,
           k.name AS key_name,
           sc.project_id,
           p.slug AS project_slug,
           CASE WHEN sr.dimension = 'user' THEN NULLIF(sr.dimension_value, '') END AS account_uuid,
           CASE WHEN sr.dimension = 'model' THEN NULLIF(sr.dimension_value, '') END AS resolved_model,
           CASE WHEN sr.dimension = 'backend' THEN NULLIF(sr.dimension_value, '') END AS backend_id,
           sr.requests,
           sr.errors,
           sr.unpriced,
           sr.cost_usd,
           sr.saving_usd,
           sr.baseline_cost_usd,
           sr.input_tokens,
           sr.output_tokens,
           sr.cache_read_tokens,
           sr.refused#{if input?, do: input_columns(), else: ""}
    FROM spend_rollups sr
    LEFT JOIN virtual_keys k ON sr.dimension = 'key' AND k.id::text = sr.dimension_value
    CROSS JOIN LATERAL (
      SELECT CASE WHEN sr.dimension = 'key'
        THEN ixq_rollup_project(k.id, sr.bucket_start, sr.requests) END AS project_id
    ) sc
    LEFT JOIN projects p ON p.id = sc.project_id
    WHERE sr.dimension <> 'identity'
    """
  end

  defp input_columns do
    """
    ,
           sr.total_input_tokens,
           sr.uncached_input_tokens,
           sr.cache_write_tokens\
    """
  end
end
