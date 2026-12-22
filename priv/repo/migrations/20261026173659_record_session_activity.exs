defmodule Ixway.Repo.Migrations.RecordSessionActivity do
  use Ecto.Migration

  # ADR-0251: the last interactive request in a browser session, recorded
  # while the session is assured, so the re-authentication window can slide.
  # Written at most about once a minute per session; nullable because a
  # session with no recorded activity is measured from its verification.
  def change do
    alter table(:users_tokens) do
      add :active_at, :utc_datetime
    end
  end
end
