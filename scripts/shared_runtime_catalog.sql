-- Read-only inventory for a disposable, fully migrated database.
-- The output contains schema metadata only. Run as the fixture owner.
WITH schemas AS (
  SELECT oid, nspname FROM pg_catalog.pg_namespace
  WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'
), relations AS (
  SELECT c.*, s.nspname FROM pg_catalog.pg_class c
  JOIN schemas s ON s.oid = c.relnamespace
), inventory AS (
  SELECT 'relation' AS family, nspname AS schema, relname AS object,
         jsonb_build_object(
           'kind', relkind, 'owner', pg_get_userbyid(relowner), 'acl', relacl,
           'options', reloptions, 'rls', relrowsecurity, 'force_rls', relforcerowsecurity,
           'partition', relispartition
         ) AS detail
  FROM relations
  WHERE relkind IN ('r', 'p', 'v', 'm', 'S', 'f')
  UNION ALL
  SELECT 'partition', c.nspname, c.relname,
         jsonb_build_object('parent', i.inhparent::regclass::text,
                            'bound', pg_get_expr(c.relpartbound, c.oid))
  FROM relations c JOIN pg_catalog.pg_inherits i ON i.inhrelid = c.oid
  WHERE c.relispartition AND c.relkind IN ('r', 'p', 'f')
  UNION ALL
  SELECT 'view', nspname, relname, jsonb_build_object('definition', pg_get_viewdef(oid))
  FROM relations WHERE relkind IN ('v', 'm')
  UNION ALL
  SELECT 'column_grant', c.nspname, c.relname, jsonb_build_object('column', a.attname, 'acl', a.attacl)
  FROM relations c JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid
  WHERE a.attnum > 0 AND NOT a.attisdropped AND a.attacl IS NOT NULL
  UNION ALL
  SELECT 'schema_grant', s.nspname, s.nspname,
         jsonb_build_object('owner', pg_get_userbyid(n.nspowner), 'acl', n.nspacl)
  FROM schemas s JOIN pg_catalog.pg_namespace n ON n.oid = s.oid
  UNION ALL
  SELECT 'index', c.nspname, c.relname,
         jsonb_build_object('definition', pg_get_indexdef(c.oid))
  FROM relations c WHERE c.relkind IN ('i', 'I')
  UNION ALL
  SELECT 'constraint', s.nspname, c.conname,
         jsonb_build_object('table', c.conrelid::regclass::text,
                            'definition', pg_get_constraintdef(c.oid),
                            'validated', c.convalidated)
  FROM pg_catalog.pg_constraint c JOIN schemas s ON s.oid = c.connamespace
  UNION ALL
  SELECT 'trigger', c.nspname, t.tgname,
         jsonb_build_object('table', c.relname, 'definition', pg_get_triggerdef(t.oid),
                            'enabled', t.tgenabled, 'internal', t.tgisinternal)
  FROM relations c JOIN pg_catalog.pg_trigger t ON t.tgrelid = c.oid
  UNION ALL
  SELECT 'policy', c.nspname, p.polname,
         jsonb_build_object('table', c.relname, 'roles', p.polroles,
                            'command', p.polcmd, 'permissive', p.polpermissive,
                            'using', pg_get_expr(p.polqual, c.oid),
                            'check', pg_get_expr(p.polwithcheck, c.oid))
  FROM relations c JOIN pg_catalog.pg_policy p ON p.polrelid = c.oid
  UNION ALL
  SELECT 'routine', s.nspname, p.proname,
         jsonb_build_object('args', pg_get_function_identity_arguments(p.oid),
                            'kind', p.prokind, 'owner', pg_get_userbyid(p.proowner),
                            'acl', p.proacl, 'security_definer', p.prosecdef,
                            'settings', p.proconfig, 'extension', e.extname)
  FROM pg_catalog.pg_proc p JOIN schemas s ON s.oid = p.pronamespace
  LEFT JOIN pg_catalog.pg_depend d
    ON d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'e'
  LEFT JOIN pg_catalog.pg_extension e ON e.oid = d.refobjid
  UNION ALL
  SELECT 'extension', n.nspname, e.extname, jsonb_build_object('version', e.extversion)
  FROM pg_catalog.pg_extension e JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
)
SELECT family, schema, object, detail FROM inventory ORDER BY family, schema, object, detail;
