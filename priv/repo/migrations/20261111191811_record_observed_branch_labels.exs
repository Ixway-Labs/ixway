defmodule Ixway.Repo.Migrations.RecordObservedBranchLabels do
  use Ecto.Migration

  def up do
    alter table(:labeled_turns) do
      add :provisional, :boolean, null: false, default: false
    end

    drop constraint(:labeled_requests, :labeled_requests_boundary_known)

    create constraint(:labeled_requests, :labeled_requests_boundary_known,
             check: "boundary IN ('closed', 'finished', 'observed')"
           )
  end

  def down do
    execute "DELETE FROM labeled_turns WHERE provisional"
    execute "DELETE FROM labeled_requests WHERE boundary = 'observed'"
    drop constraint(:labeled_requests, :labeled_requests_boundary_known)

    create constraint(:labeled_requests, :labeled_requests_boundary_known,
             check: "boundary IN ('closed', 'finished')"
           )

    alter table(:labeled_turns) do
      remove :provisional
    end
  end
end
