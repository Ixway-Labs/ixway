defmodule Ixway.Repo.Migrations.CreateBlockGraph do
  use Ecto.Migration

  # Content-addressed blocks and the prefix graph over them.
  #
  # "Chain" in this schema means the tamper-evident ledger chain and nothing
  # else. Everything here says "prefix".
  #
  # ## Content is a tier, identity is not
  #
  # Raw capture is per-key, time-boxed, and off by default — so a
  # derivation layer that could only run from retained bytes would produce
  # nothing at all in the deployments that matter most. It does not have to:
  # attribution needs block *hashes and lengths*, which are metadata, not the
  # payload. Those are computed at settlement from the bytes already in hand
  # and are always present.
  #
  # `content` and `preview` are the optional tier, written only when the
  # virtual key's capture policy allows, and `content_omitted` says which
  # happened. Retention then forgets content without touching identity, so the
  # prefix graph and every attributed number survive a purge intact.

  def change do
    create table(:content_blocks, primary_key: false) do
      # Full 32-byte sha256 of the canonical form. Not 24 hex chars: the ledger
      # already stores full-width sha256 in bytea (row_hash, prev_row_hash,
      # idempotency_key), and two hash conventions in one schema is the same
      # naming hazard one level down.
      add :hash, :binary, primary_key: true
      add :block_hash_version, :smallint, null: false

      # Open list — unknown wire types persist as their type, never rejected.
      add :block_type, :text, null: false
      add :section, :text, null: false

      # NULL for tools and system. Open on the message side: the corpus sends
      # role:"system" inside `messages`, which the documented API does not admit.
      add :role, :text

      # Measured on the same canonical form the hash is taken over, so a
      # block's length cannot depend on which wire representation carried it.
      add :char_len, :integer, null: false
      add :byte_len, :integer, null: false

      # sha256 of the text payload alone — identity, not content. Accretion's
      # subagent spawn edge is per-block prompt equality, and this makes it an
      # index lookup rather than a scan over stored bodies.
      add :text_sha256, :binary

      # The optional tier. NULL with content_omitted = true is the normal state
      # under a no-capture policy, and is not a defect.
      add :content, :binary
      add :preview, :text
      add :content_omitted, :boolean, null: false, default: true

      add :tool_name, :text
      add :first_seen_at, :utc_datetime_usec, null: false
      add :content_forgotten_at, :utc_datetime_usec
    end

    create index(:content_blocks, [:block_type])
    create index(:content_blocks, [:tool_name], where: "tool_name IS NOT NULL")
    create index(:content_blocks, [:text_sha256], where: "text_sha256 IS NOT NULL")

    # The retention sweep, and the "how much payload are we holding" question.
    create index(:content_blocks, [:first_seen_at], where: "NOT content_omitted")

    create table(:request_blocks, primary_key: false) do
      add :gateway_request_id,
          references(:gateway_requests, type: :binary_id, on_delete: :delete_all),
          primary_key: true

      add :position, :integer, primary_key: true

      add :section, :text, null: false
      add :message_index, :integer, null: false
      add :block_index, :integer, null: false

      # No on_delete: blocks are shared across requests and tenants. Deleting a
      # still-referenced block must fail loudly rather than orphan the index.
      add :block_hash, references(:content_blocks, column: :hash, type: :binary), null: false

      # Per-observation, not identity. NULL means no breakpoint here, which is
      # distinct from an empty object. Breakpoints migrate across requests over
      # byte-identical content, which is why this is recorded per position and
      # excluded from the hash.
      add :cache_control, :map

      # Participates in prefix comparison. False for thinking blocks, which
      # context_management's clear_thinking legitimately removes from replayed
      # history. Named prefix_visible, not chainable: "chain" means the ledger.
      add :prefix_visible, :boolean, null: false, default: true
    end

    create constraint(:request_blocks, :request_blocks_section_known,
             check: "section IN ('tools', 'system', 'messages')"
           )

    # THE PREFIX WALK: index-only fetch of one request's thinking-stripped hash
    # sequence, run once for the child and once per surviving candidate.
    create index(:request_blocks, [:gateway_request_id, :position],
             name: :request_blocks_prefix_walk_idx,
             include: [:block_hash],
             where: "prefix_visible"
           )

    create index(:request_blocks, [:block_hash])

    alter table(:gateway_requests) do
      # Everything below is written at SETTLEMENT, from the envelope, not by
      # the deriver. That is what makes the candidate scan order-independent:
      # a request is a usable parent the moment its ledger row exists, so a
      # deriver running out of order cannot silently pick a shallower parent
      # and double-bill the difference.
      add :total_input_tokens, :bigint
      add :first_block_hash, :binary
      add :block_count, :integer
      add :prefix_visible_block_count, :integer
      add :block_hash_version, :smallint
      add :tools_fingerprint, :binary
      add :system_fingerprint, :binary

      # Written by the deriver. Not read by the candidate scan.
      add :prefix_parent_id,
          references(:gateway_requests, type: :binary_id, on_delete: :nilify_all)

      # NULL and 0 are different facts. NULL = no parent, or a parent whose
      # child has no usage. 0 = a verified parent whose content this request
      # re-sent byte-identically, a genuinely free extension.
      add :prefix_delta, :bigint
      add :prefix_break, :text
      add :prefix_break_detail, :map
      add :derived_at, :utc_datetime_usec
      add :derive_version, :integer
    end

    create constraint(:gateway_requests, :gateway_requests_prefix_break_known,
             check: """
             prefix_break IS NULL OR prefix_break IN
               ('compaction', 'model_switch', 'tools_change', 'system_change', 'root')
             """
           )

    # A parent and a break are mutually exclusive answers to one question.
    # Both NULL after derivation is the THIRD state — ineligible, meaning the
    # request carried no usage to difference. Labelling a quota probe "root"
    # is a lie the waste report would go on to price.
    create constraint(:gateway_requests, :gateway_requests_prefix_exclusive,
             check: "num_nonnulls(prefix_parent_id, prefix_break) <= 1"
           )

    create constraint(:gateway_requests, :gateway_requests_prefix_delta_needs_parent,
             check: "prefix_delta IS NULL OR prefix_parent_id IS NOT NULL"
           )

    # THE CANDIDATE LOOKUP. resolved_model is in INCLUDE rather than the key:
    # the walk has to SEE differently-modelled candidates in order to diagnose
    # model_switch rather than mislabel it root. The idle window is a
    # query-time range on requested_at — now() is not immutable.
    create index(:gateway_requests, [:virtual_key_id, :first_block_hash, :requested_at],
             name: :gateway_requests_prefix_candidates_idx,
             include: [
               :agent_id,
               :resolved_model,
               :total_input_tokens,
               :prefix_visible_block_count,
               :block_hash_version
             ],
             where: "first_block_hash IS NOT NULL"
           )

    create index(:gateway_requests, [:prefix_parent_id], where: "prefix_parent_id IS NOT NULL")

    create index(:gateway_requests, [:prefix_break, :requested_at],
             where: "prefix_break IS NOT NULL"
           )

    # The reingest backfill queue and the pipeline-health count.
    create index(:gateway_requests, [:requested_at],
             name: :gateway_requests_underived_idx,
             where: "derived_at IS NULL"
           )
  end
end
