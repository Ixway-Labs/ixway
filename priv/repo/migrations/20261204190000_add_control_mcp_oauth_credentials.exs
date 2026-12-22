defmodule Ixway.Repo.Migrations.AddControlMcpOauthCredentials do
  use Ecto.Migration

  def change do
    alter table(:mcp_tokens) do
      add :oauth_client_id, :text
      add :oauth_resource, :text
      add :oauth_access_hash, :binary
      add :oauth_access_expires_at, :utc_datetime
      add :oauth_generation, :bigint
    end

    create unique_index(:mcp_tokens, [:oauth_access_hash], where: "oauth_access_hash IS NOT NULL")

    create constraint(:mcp_tokens, :mcp_token_oauth_fields,
             check: """
             num_nonnulls(oauth_client_id, oauth_resource, oauth_access_hash,
                          oauth_access_expires_at, oauth_generation) = 0 OR
               (num_nonnulls(oauth_client_id, oauth_resource, oauth_access_hash,
                             oauth_access_expires_at, oauth_generation) = 5 AND
                oauth_generation > 0 AND octet_length(oauth_access_hash) = 32 AND
                oauth_access_expires_at <= expires_at)
             """
           )
  end
end
