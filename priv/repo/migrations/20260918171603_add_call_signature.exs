defmodule Ixway.Repo.Migrations.AddCallSignature do
  @moduledoc """
  A tool call's identity with the provider's per-invocation id removed.

  Every `tool_use` and `tool_result` block carries the id the provider minted
  for that one invocation, and the id is inside the content the block hash is
  taken over. So two byte-identical calls — the same command, the same
  arguments, the same answer — are two different blocks, and the question "did
  this agent already do this?" cannot be asked of the observation plane at all.
  On one measured corpus that is 1,154 distinct `use_block_hash` values for
  1,155 calls.

  `call_sha256` is the same content hashed without that id, so identical work
  collides on purpose. It sits on `content_blocks` rather than on `tool_calls`
  for three reasons: it is a property of the content, not of the pairing; it is
  computed during the block walk from bytes in hand, so a deployment with
  capture off still gets it; and a block shared by many requests is hashed
  once.

  Nullable and not backfilled here — `mix ixway.call_signatures` fills it from
  retained content. The block hash is unchanged, so `block_hash_version` stays
  where it is: this adds a second way to ask about a block, never a new
  identity for one.
  """

  use Ecto.Migration

  def change do
    alter table(:content_blocks) do
      add :call_sha256, :binary
    end

    # Every read is "which other blocks share this signature", so the index is
    # on the signature alone. Partial: it is null for every block that is not
    # a tool call or its result, which is the large majority of rows.
    create index(:content_blocks, [:call_sha256], where: "call_sha256 IS NOT NULL")
  end
end
