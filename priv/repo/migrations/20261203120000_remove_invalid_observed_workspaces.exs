defmodule Ixway.Repo.Migrations.RemoveInvalidObservedWorkspaces do
  use Ecto.Migration

  def up do
    invalid = """
    entry.item ->> 'source' = 'observed'
    AND entry.item ->> 'workspace' IS NOT NULL
    AND entry.item ->> 'workspace' !~ '^(/|~(/|$))[^[:cntrl:]<>]*$'
    """

    for table <- [:turn_insights, :session_insights] do
      execute("""
      UPDATE #{table} i
      SET work_context = jsonb_set(i.work_context, '{contexts}', COALESCE((
        SELECT jsonb_agg(entry.item ORDER BY entry.position)
        FROM jsonb_array_elements(i.work_context -> 'contexts') WITH ORDINALITY AS entry(item, position)
        WHERE (#{invalid}) IS NOT TRUE
      ), '[]'::jsonb))
      WHERE EXISTS (
        SELECT 1 FROM jsonb_array_elements(i.work_context -> 'contexts') AS entry(item)
        WHERE #{invalid}
      )
      """)
    end
  end

  # Removed values described prose or relative locations that cannot identify a workspace.
  def down, do: :ok
end
