defmodule Ixway.Repo.Migrations.AddAuditToolCommandMatch do
  use Ecto.Migration

  def change do
    execute(
      """
      CREATE FUNCTION public.ixway_audit_tool_command_matches(payload bytea, pattern text, OUT matches boolean)
      LANGUAGE plpgsql IMMUTABLE STRICT SECURITY INVOKER SET search_path = pg_catalog AS $$
      DECLARE
        tool_use jsonb;
      BEGIN
        BEGIN
          tool_use := convert_from(payload, 'UTF8')::jsonb;
        EXCEPTION WHEN data_exception THEN
          RETURN;
        END;

        matches := COALESCE(
          COALESCE(tool_use #>> '{input,command}', tool_use #>> '{input,cmd}') ~ pattern,
          false
        );
      END;
      $$
      """,
      "DROP FUNCTION public.ixway_audit_tool_command_matches(bytea, text)"
    )
  end
end
