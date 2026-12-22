defmodule Ixway.Repo.Migrations.MessageProvenance do
  use Ecto.Migration

  # ADR-0036: a thread reconstructed from a rendered `/v1/completions` prompt
  # is not a thread the client asserted, and the two must not be summed as if
  # they were. `client` is the default because every row written before this
  # migration was one the client sent as `messages` — the reconstruction path
  # did not exist to produce anything else.
  def change do
    alter table(:messages) do
      add :provenance, :text, null: false, default: "client"
    end

    create constraint(:messages, :messages_provenance_known,
             check: "provenance IN ('client', 'template', 'prompt')"
           )
  end
end
