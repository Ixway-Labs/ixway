defmodule Ixway.Repo.Migrations.VersionProjectConfiguration do
  use Ecto.Migration

  def up do
    alter table(:projects) do
      add :revision, :bigint, null: false, default: 1
    end

    execute """
    CREATE FUNCTION projects_bump_revision() RETURNS trigger AS $$
    BEGIN
      NEW.revision := OLD.revision + 1;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """

    execute "CREATE TRIGGER projects_bump_revision BEFORE UPDATE ON projects FOR EACH ROW EXECUTE FUNCTION projects_bump_revision()"
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade project configuration revisions. " <>
            "Use forward repair or restore the premigration database and required encryption keys."
  end
end
