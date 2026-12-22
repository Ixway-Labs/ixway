defmodule Ixway.Repo.Migrations.EraseNewsReaderRecordsWithAccount do
  @moduledoc """
  Product news (Tayori) keys a signed-in reader as the text `user:<id>`, which
  no foreign key can follow. Deleting an account deletes that person's
  read, dismissal, reaction and view rows with it, as `on_delete: :delete_all`
  does for the account's other records, and removes `user:<id>` from the
  audiences of targeted posts while keeping each post.

  An empty audience means everyone, so a post addressed only to the deleted
  person is given the audience `user:erased`, which no reader resolves to,
  instead of becoming visible to every reader.
  """
  use Ecto.Migration

  def up do
    execute """
    CREATE FUNCTION ixway_erase_news_reader() RETURNS trigger LANGUAGE plpgsql
    SET search_path=pg_catalog,public AS $$
    DECLARE
      subject text := 'user:' || OLD.id::text;
    BEGIN
      DELETE FROM public.tayori_reads WHERE reader = subject;
      DELETE FROM public.tayori_dismissals WHERE reader = subject;
      DELETE FROM public.tayori_reactions WHERE reader = subject;
      DELETE FROM public.tayori_views WHERE reader = subject;

      UPDATE public.tayori_entries
      SET segments = CASE
            WHEN cardinality(array_remove(segments, subject::varchar)) = 0
              THEN ARRAY['user:erased']::varchar[]
            ELSE array_remove(segments, subject::varchar)
          END
      WHERE subject::varchar = ANY(segments);

      RETURN OLD;
    END $$
    """

    execute """
    CREATE TRIGGER users_erase_news_reader AFTER DELETE ON users
      FOR EACH ROW EXECUTE FUNCTION ixway_erase_news_reader()
    """
  end

  def down do
    execute "DROP TRIGGER users_erase_news_reader ON users"
    execute "DROP FUNCTION ixway_erase_news_reader()"
  end
end
