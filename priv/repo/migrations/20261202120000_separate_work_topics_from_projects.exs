defmodule Ixway.Repo.Migrations.SeparateWorkTopicsFromProjects do
  use Ecto.Migration

  # A work project is its repository; what a label guessed the work was about
  # is a topic. Labels written before this distinction stored every guess as
  # an `inferred` work context, so one planning session read as ten projects.
  # Those names move to `topics` unchanged, and directory-only observations of
  # temporary trees (never a project) leave the context. Session labels are
  # then re-derived by the session digest v3 rekey; no backend call happens
  # here.
  @throwaway ~S"^(?:(?:/private)?/(?:var/)?tmp(?:/|$)|(?:/private)?/var/folders/|~/Documents/Codex/[0-9]{4}-[0-9]{2}-[0-9]{2}(?:/|$))"

  def up do
    for table <- [:turn_insights, :session_insights] do
      alter table(table) do
        add_if_not_exists :topics, {:array, :text}, null: false, default: []
      end
    end

    flush()

    for {table, limit} <- [turn_insights: 5, session_insights: 8] do
      execute("""
      UPDATE #{table} i SET
        topics = COALESCE((
          SELECT array_agg(name ORDER BY name) FROM (
            SELECT DISTINCT c ->> 'name' AS name
            FROM jsonb_array_elements(i.work_context -> 'contexts') c
            WHERE c ->> 'source' = 'inferred' AND COALESCE(c ->> 'name', '') <> ''
            ORDER BY 1
            LIMIT #{limit}
          ) names
        ), '{}'),
        work_context = jsonb_build_object('contexts', COALESCE((
          SELECT jsonb_agg(e.c ORDER BY e.n)
          FROM jsonb_array_elements(i.work_context -> 'contexts') WITH ORDINALITY AS e(c, n)
          WHERE e.c ->> 'source' IS DISTINCT FROM 'inferred'
            AND NOT (e.c ->> 'source' = 'observed' AND e.c ->> 'repository' IS NULL
                     AND COALESCE(e.c ->> 'workspace', '') ~ '#{@throwaway}')
        ), '[]'::jsonb))
      WHERE jsonb_path_exists(i.work_context, '$.contexts[*] ? (@.source == "inferred")')
         OR EXISTS (
           SELECT 1 FROM jsonb_array_elements(i.work_context -> 'contexts') c
           WHERE c ->> 'source' = 'observed' AND c ->> 'repository' IS NULL
             AND COALESCE(c ->> 'workspace', '') ~ '#{@throwaway}'
         )
      """)
    end
  end

  # The moved names exist only in `topics` now. Rollback retains the column
  # rather than discarding them; older readers ignore it.
  def down, do: :ok
end
