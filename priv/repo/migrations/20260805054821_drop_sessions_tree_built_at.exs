defmodule Ixway.Repo.Migrations.DropSessionsTreeBuiltAt do
  use Ecto.Migration

  @moduledoc """
  `tree_built_at` tracked the deleted `TreeRebuild` Oban worker's last run.
  When the tree moved to computed-on-read (`flame_nodes` as a cache),
  the commit declared the column gone but only removed its writers — every
  row has been NULL since. This finishes the removal.
  """

  def change do
    alter table(:sessions) do
      remove :tree_built_at, :utc_datetime_usec
    end
  end
end
