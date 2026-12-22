defmodule Ixway.Repo.Migrations.AddVirtualKeyRole do
  use Ecto.Migration

  # ADR-0030: a key flagged `role: extraction` marks ixway-originated labeling
  # traffic structurally — the gateway classifies it `ixway_extraction` from
  # the ETS-warmed key record, never from prompt text. NULL is an ordinary
  # client key. Future ixway-originated call sites (fingerprinting, cache
  # embedding) get new role values, not new detection heuristics; the closed
  # list is enforced by the changeset, like `status`.
  def change do
    alter table(:virtual_keys) do
      add :role, :text
    end
  end
end
