defmodule Ixway.Repo.Migrations.AddToolCallDigests do
  @moduledoc """
  Canonical digests of a tool call's input and result, written at accretion.
  Rows accreted earlier stay NULL until the tool-call digest backfill fills
  those whose content is still retained; NULL means unknown, never "differs".
  """
  use Ecto.Migration

  def change do
    alter table(:tool_calls) do
      add :input_sha256, :binary
      add :result_sha256, :binary
    end

    # Retry grouping looks up one agent's attempts at one operation.
    create index(:tool_calls, [:agent_id, :tool_name, :input_sha256],
             where: "input_sha256 IS NOT NULL"
           )
  end
end
