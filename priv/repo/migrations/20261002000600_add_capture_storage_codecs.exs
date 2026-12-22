defmodule Ixway.Repo.Migrations.AddCaptureStorageCodecs do
  use Ecto.Migration

  def up do
    # Metadata-only additions; payload conversion is a bounded operator task.
    alter table(:capture_chunks) do
      add :codec, :smallint, null: false, default: 0
    end

    alter table(:raw_captures) do
      add :response_codec, :smallint, null: false, default: 0
      add :forwarded_chunks, {:array, :binary}
      add :forwarded_bytes, :bigint
      add :forwarded_sha256, :binary
    end
  end

  def down do
    # Refuse to discard the information needed to read retained bytes.
    execute """
    DO $$ BEGIN
      IF EXISTS (SELECT 1 FROM capture_chunks WHERE codec <> 0)
         OR EXISTS (SELECT 1 FROM raw_captures WHERE response_codec <> 0
                    OR forwarded_chunks IS NOT NULL) THEN
        RAISE EXCEPTION 'decode compressed captures and materialize forwarded bodies before rollback';
      END IF;
    END $$;
    """

    alter table(:raw_captures) do
      remove :response_codec
      remove :forwarded_chunks
      remove :forwarded_bytes
      remove :forwarded_sha256
    end

    alter table(:capture_chunks), do: remove(:codec)
  end
end
