defmodule Ixway.Repo.Migrations.AddPolicyOverrideToVirtualKeys do
  use Ecto.Migration

  # An operator flag: a key with it may switch routing policy with the
  # `x-ixway-policy` header. Every existing key is ordinary, so the header can
  # only narrow its routing from now on.
  def change do
    alter table(:virtual_keys) do
      add :policy_override, :boolean, null: false, default: false
    end
  end
end
