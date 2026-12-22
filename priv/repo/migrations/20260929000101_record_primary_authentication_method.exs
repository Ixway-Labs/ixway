defmodule Ixway.Repo.Migrations.RecordPrimaryAuthenticationMethod do
  use Ecto.Migration

  def up do
    alter table(:users_tokens) do
      add :authenticated_method, :string, null: false, default: "legacy"
    end

    # Pending admission alone is insufficient: owner bootstrap could reactivate
    # an old cookie or email capability with newly elevated read authority.
    # These preauthorization proofs have no trustworthy primary-method binding.
    execute """
    DELETE FROM users_tokens
    WHERE authenticated_method = 'legacy'
      AND (context IN ('session', 'login') OR context LIKE 'change:%')
    """

    create constraint(:users_tokens, :users_tokens_authentication_method,
             check: "authenticated_method IN ('legacy', 'magic_link', 'password')"
           )
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade persisted authentication assurance. " <>
            "Use forward repair or restore the premigration database and required encryption keys."
  end
end
