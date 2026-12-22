defmodule Ixway.Repo.Migrations.AddPromptCacheDiscipline do
  use Ecto.Migration

  def change do
    alter table(:gateway_requests) do
      add :prompt_cache_arm, :text
      add :prompt_cache_outcome, :text
      add :prompt_cache_detail, :map
    end

    create index(:gateway_requests, [:prompt_cache_arm, :prompt_cache_outcome],
             name: :gateway_requests_prompt_cache_idx,
             where: "prompt_cache_arm IS NOT NULL"
           )
  end
end
