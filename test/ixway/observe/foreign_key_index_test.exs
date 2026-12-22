defmodule Ixway.Observe.ForeignKeyIndexTest do
  @moduledoc """
  Every foreign key must have an index on its *referencing* side.

  Ecto's `references/2` creates the constraint and never the index, so this
  gap opens silently every time a schema grows a reference. Postgres needs
  that index to answer "which rows point at the row being deleted?"; without
  it the answer is a sequential scan of the referencing table, once per
  deleted row.

  Four such columns had accumulated before
  `20260816204845_add_missing_foreign_key_indexes`. The worst,
  `token_attributions.superseded_by`, sat under the delete that
  `Attribute.attribute/1` issues on every derive: on a development database of 868k
  attributions it had driven 2.1M sequential scans reading 1.81 trillion
  tuples, each delete took 3-9s, and derive discarded more jobs to connection
  timeouts than it completed. Adding the index raised throughput ~58x.

  Nothing about that failure is visible in a fixture-scale test — the scan is
  correct, just quadratic — which is exactly why the invariant is asserted
  against the schema rather than against behaviour.
  """

  use Ixway.DataCase, async: true

  test "every foreign key's referencing column is indexed" do
    # A leading-column match is what Postgres requires: an index on (a, b)
    # serves a foreign key on (a), but one on (b, a) does not.
    %{rows: rows} =
      Repo.query!("""
      SELECT src.relname,
             (SELECT string_agg(a.attname, ',' ORDER BY x.ord)
                FROM unnest(c.conkey) WITH ORDINALITY AS x(attnum, ord)
                JOIN pg_attribute a
                  ON a.attrelid = c.conrelid AND a.attnum = x.attnum)
        FROM pg_constraint c
        JOIN pg_class src ON src.oid = c.conrelid
       WHERE c.contype = 'f'
         AND NOT EXISTS (
               SELECT 1 FROM pg_index i
                WHERE i.indrelid = c.conrelid
                  AND (i.indkey::int2[])[0:array_length(c.conkey, 1) - 1] @> c.conkey[1:1]
             )
      """)

    unindexed = Enum.map(rows, fn [table, cols] -> "#{table}.#{cols}" end)

    assert unindexed == [],
           """
           Foreign keys with no index on the referencing column:

             #{Enum.join(unindexed, "\n  ")}

           Add `create index(:table, [:column])` in a migration. Without it,
           every delete of a referenced row sequentially scans the table above.
           """
  end
end
