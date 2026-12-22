defmodule Ixway.Repo.Migrations.AddToolNetworkToContentBlocks do
  use Ecto.Migration

  # The network destinations a use block states (`Ixway.Observe.NetworkTargets`),
  # kept beside the block's identity like ADR-0289's invocation columns, so a
  # deployment that stores no content still has them. `{"v": version,
  # "targets": [...]}` for a tool_use/server_tool_use block, NULL otherwise.
  # Nullable and default-free, so adding it rewrites no rows; earlier blocks
  # gain it when their history is next sent.
  def change do
    alter table(:content_blocks) do
      add :tool_network, :map
    end
  end
end
