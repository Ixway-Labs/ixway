defmodule Ixway.Repo.Migrations.AddToolMetadataToContentBlocks do
  use Ecto.Migration

  # ADR-0278: a tool block's call id, error flag and spawn-brief hashes are
  # stored with its identity, so accretion can pair tool calls when the
  # block's content was never stored. Nullable and default-free, so adding
  # them rewrites no existing row.
  def change do
    alter table(:content_blocks) do
      add :tool_call_id, :text
      add :tool_is_error, :boolean
      add :tool_prompt_sha256s, {:array, :binary}
    end
  end
end
