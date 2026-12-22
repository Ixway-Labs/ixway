defmodule Ixway.Repo.Migrations.AllowTaskKindJudgments do
  @moduledoc """
  ADR-0287: a Task intent profile's judge asks which of the operator's tasks a
  request is doing, recorded as System One judgments with purpose `kind`.
  Only the purpose check widens; no column, index or row changes.

  The wider check is added `NOT VALID` — a brief `ACCESS EXCLUSIVE` lock and
  no scan — and validated in a transaction of its own, which scans under
  `SHARE UPDATE EXCLUSIVE` and so blocks neither reads nor judgment writes.
  Each statement commits by itself, so a rerun after an interrupted
  validation starts again cleanly.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @wide ~w(task answer extraction_turn extraction_session kind)
  @narrow ~w(task answer extraction_turn extraction_session)

  def up, do: purposes(@wide)

  # Refuses rather than deleting evidence: a kind row is a ledgered judge
  # call, which the narrower constraint cannot hold. Checked before anything
  # changes, so a refused rollback leaves the wider check in place.
  def down do
    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM system_one_judgments WHERE purpose = 'kind') THEN
        RAISE EXCEPTION 'system_one_judgments holds kind judgments; refusing to narrow its purpose check';
      END IF;
    END
    $$
    """)

    purposes(@narrow)
  end

  defp purposes(allowed) do
    list = Enum.map_join(allowed, ", ", &"'#{&1}'")

    execute(
      "ALTER TABLE system_one_judgments DROP CONSTRAINT IF EXISTS system_one_purpose, " <>
        "ADD CONSTRAINT system_one_purpose CHECK (purpose IN (#{list})) NOT VALID"
    )

    execute("ALTER TABLE system_one_judgments VALIDATE CONSTRAINT system_one_purpose")
  end
end
