defmodule Ixway.Repo.Migrations.AddTokenAttributionsLivePairIndex do
  use Ecto.Migration

  # Per-turn token sums probe attributions by (block_hash, agent_id), and the
  # single-column block_hash index makes that probe read every agent's rows
  # for a hot content-addressed hash — on one real deployment, 2,211 rows
  # fetched per probe to keep 4. Hot hashes are shared by construction, and
  # repeated tasks (the recurrence report's subject) are the hottest. The
  # composite live index makes the pair probe exact; the call-selection join
  # uses the same shape.
  def change do
    create index(:token_attributions, [:block_hash, :agent_id],
             where: "superseded_by IS NULL",
             name: :token_attributions_live_pair_idx
           )
  end
end
