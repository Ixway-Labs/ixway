defmodule Ixway.Repo.Migrations.AddToolAskedToContentBlocks do
  use Ecto.Migration

  # What a web search or fetch asked for (`Ixway.Observe.ToolAsked`), kept
  # beside the block's identity like `tool_network`, so a deployment that
  # stores no bodies still has it. `{"v", "facts", "text" | "withheld"}` for a
  # use or provider search-result block, NULL otherwise. Nullable and
  # default-free, so adding it rewrites no rows; earlier blocks gain it when
  # their history is next sent.
  def change do
    alter table(:content_blocks) do
      add :tool_asked, :map
    end
  end
end
