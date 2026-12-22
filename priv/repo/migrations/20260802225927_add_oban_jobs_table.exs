defmodule Ixway.Repo.Migrations.AddObanJobsTable do
  use Ecto.Migration

  def up, do: Oban.Migration.up(version: 14)

  # Rolling all the way back to version 1 removes all Oban tables.
  def down, do: Oban.Migration.down(version: 1)
end
