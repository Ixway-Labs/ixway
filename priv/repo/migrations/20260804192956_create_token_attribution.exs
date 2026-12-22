defmodule Ixway.Repo.Migrations.CreateTokenAttribution do
  use Ecto.Migration

  # Tokens attributed to the blocks that caused them.
  #
  # ## `basis` is not decoration
  #
  # A span's budget depends on its place in the prefix graph: a chained request
  # is budgeted at its `prefix_delta` (the new content only), an unchained one
  # at its whole `total_input`. Summing those into one column with nothing
  # distinguishing them makes the reconciliation identity arithmetically
  # impossible — a 70.9% shortfall — and the obvious "fix" (budget everything
  # at `total_input`) restores the identity by reintroducing exactly the O(n²)
  # double count attribution exists to eliminate.
  #
  # So the unit is written down. `delta` means incremental new content, `full`
  # means an entire prompt, `repeat` means content suppressed because an
  # earlier unchainable call already carried it.
  #
  # ## The shortfall is replay cost, and it is the product
  #
  # Once the unit is explicit the identity holds by definition:
  #
  #     billed = attributable + replay_cost
  #
  # Measured on the reference corpus: 1,195,658 billed = 347,652 attributable
  # + 848,006 replay. On real traffic it is 97.3% replay. That is what caching
  # exists to reduce and what the waste report prices — not an error term.

  def change do
    create table(:token_attributions, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :gateway_request_id,
          references(:gateway_requests, type: :binary_id, on_delete: :delete_all),
          null: false

      add :agent_id, references(:agents, type: :binary_id, on_delete: :nilify_all)

      # No on_delete: blocks are shared, and deleting a referenced one must
      # fail loudly rather than orphan an attributed number.
      add :block_hash, references(:content_blocks, column: :hash, type: :binary), null: false

      add :direction, :text, null: false
      add :tokens, :integer, null: false

      # How the number was arrived at. Rendered as desaturation in the
      # UI, because an estimate that looks like a measurement is worse than no
      # number at all.
      add :method, :text, null: false

      # What the span's budget meant. See the module comment above.
      add :basis, :text, null: false

      # L2 pinning is non-destructive: a better measurement supersedes an
      # estimate rather than overwriting it, so the provenance of a changed
      # number survives.
      add :superseded_by,
          references(:token_attributions, type: :binary_id, on_delete: :nilify_all)

      add :inserted_at, :utc_datetime_usec, null: false
    end

    create constraint(:token_attributions, :token_attributions_direction_known,
             check: "direction IN ('input', 'output')"
           )

    create constraint(:token_attributions, :token_attributions_basis_known,
             check: "basis IN ('delta', 'full', 'repeat')"
           )

    create constraint(:token_attributions, :token_attributions_method_known,
             check: """
             method IN ('usage_exact', 'delta_exact', 'cache_zone_exact',
                        'image_formula', 'count_tokens', 'estimate', 'repeat')
             """
           )

    # Apportionment produces non-negative integers by construction; the
    # database says so too, because a negative attribution would silently
    # cancel a real one in every aggregate.
    create constraint(:token_attributions, :token_attributions_tokens_non_negative,
             check: "tokens >= 0"
           )

    create index(:token_attributions, [:gateway_request_id])
    create index(:token_attributions, [:block_hash])
    create index(:token_attributions, [:agent_id], where: "agent_id IS NOT NULL")

    # The live set: everything not superseded by a better measurement. This is
    # what every sum reads.
    create index(:token_attributions, [:gateway_request_id, :direction],
             name: :token_attributions_live_idx,
             where: "superseded_by IS NULL"
           )

    alter table(:gateway_requests) do
      # The span budget actually apportioned, and what it meant. Stored rather
      # than recomputed so a reader can check the invariant without re-deriving
      # the graph.
      add :attribution_budget, :bigint
      add :attribution_basis, :text
      add :attributed_at, :utc_datetime_usec
    end

    create constraint(:gateway_requests, :gateway_requests_attribution_basis_known,
             check: "attribution_basis IS NULL OR attribution_basis IN ('delta', 'full')"
           )
  end
end
