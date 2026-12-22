defmodule Ixway.Repo.Migrations.CreateDeriveClaims do
  use Ecto.Migration

  def change do
    execute(
      """
      CREATE UNLOGGED TABLE derive_claims (
        request_id uuid PRIMARY KEY REFERENCES gateway_requests(id) ON DELETE CASCADE,
        owner uuid NOT NULL,
        expires_at timestamptz NOT NULL
      )
      """,
      "DROP TABLE derive_claims"
    )
  end
end
