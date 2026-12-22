defmodule Ixway.Repo.Migrations.AddToolDigestsToContentBlocks do
  use Ecto.Migration

  # ADR-0278 kept a tool block's call id, error flag and spawn-brief hashes
  # beside its identity, but not the input/result digests `tool_calls` also
  # derives from the bytes in hand. Without them a call accreted from a block
  # whose content was not stored has no operation identity, so retry and
  # repetition analyses abstain on every capture-off call. Nullable and
  # default-free, so adding them rewrites no existing row.
  def change do
    alter table(:content_blocks) do
      add :tool_input_sha256, :binary
      add :tool_result_sha256, :binary
    end
  end
end
