defmodule Ixway.Repo.Migrations.AddAssertedUserIdentity do
  use Ecto.Migration

  # ADR-0065 D2: a client may assert who is behind a request — OpenAI's
  # top-level `user` string or an `x-ixway-user` header — and the gateway
  # records it *as an assertion*, beside `account_uuid`, with where it came
  # from. It is never read for authentication, budget or rate limiting; it
  # exists so an OpenAI-dialect client can attribute to a person without a
  # key mapping.
  #
  # `sessions.asserted_user` is lifted from the opening request the way
  # `account_uuid` is (`Ixway.Observe.Identity.open/1`); `mix
  # ixway.org.backfill` fills history and rebuilds the spend rollup, whose
  # `identity` composite gains the user and the application as components.
  #
  # `application_default` is the identity source the per-application
  # principal seed writes, the application-shaped twin of `key_default`.
  def up do
    alter table(:gateway_requests) do
      add :asserted_user, :text
      add :asserted_user_source, :text
    end

    create index(:gateway_requests, [:asserted_user, :requested_at],
             where: "asserted_user IS NOT NULL"
           )

    alter table(:sessions) do
      add :asserted_user, :text
    end

    drop constraint(:principal_identities, :principal_identities_source_check)

    create constraint(:principal_identities, :principal_identities_source_check,
             check:
               "source IN ('manual', 'key_default', 'application_default', 'scim', 'naming_rule')"
           )
  end

  def down do
    drop constraint(:principal_identities, :principal_identities_source_check)

    create constraint(:principal_identities, :principal_identities_source_check,
             check: "source IN ('manual', 'key_default', 'scim', 'naming_rule')"
           )

    alter table(:sessions) do
      remove :asserted_user
    end

    drop index(:gateway_requests, [:asserted_user, :requested_at])

    alter table(:gateway_requests) do
      remove :asserted_user_source
      remove :asserted_user
    end
  end
end
