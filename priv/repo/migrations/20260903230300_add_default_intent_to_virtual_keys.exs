defmodule Ixway.Repo.Migrations.AddDefaultIntentToVirtualKeys do
  use Ecto.Migration

  # Nullable, and no foreign key: intents are configuration, not rows. Whether
  # the name still resolves is a request-time question the Registry answers.
  def change do
    alter table(:virtual_keys) do
      add :default_intent, :string
    end
  end
end
