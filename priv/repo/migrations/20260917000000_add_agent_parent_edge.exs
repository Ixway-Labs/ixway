defmodule Ixway.Repo.Migrations.AddAgentParentEdge do
  use Ecto.Migration

  # ADR-0113. `x-ixway-parent-agent-id` has been read, bounded and stored on
  # `gateway_requests` since the header vocabulary was written, and read by
  # nothing: the agent graph was flat because the one column that could nest it
  # had no home on `agents`. Two columns, for the same reason `tool_calls`
  # carries both `tool_use_id` and `spawned_agent_id` — the key is what the
  # client asserted (always available, even before the parent's own first
  # request has accreted), and the id is the edge once it resolves.
  def change do
    alter table(:agents) do
      add :parent_agent_key, :text
      add :parent_agent_id, references(:agents, type: :binary_id, on_delete: :nilify_all)
    end

    create index(:agents, [:parent_agent_id], where: "parent_agent_id IS NOT NULL")

    # A spawn call that fans out — `delegate` takes up to three tasks — spawns
    # several agents from one `tool_use`, so the agent side of the edge is
    # many-to-one and the call side names only the first child linked.
    alter table(:tool_calls) do
      add :prompt_sha256s, {:array, :binary}
    end

    execute(
      "UPDATE tool_calls SET prompt_sha256s = ARRAY[prompt_sha256] WHERE prompt_sha256 IS NOT NULL",
      "UPDATE tool_calls SET prompt_sha256 = prompt_sha256s[1] WHERE prompt_sha256s IS NOT NULL"
    )

    alter table(:tool_calls) do
      remove :prompt_sha256, :binary
    end
  end
end
