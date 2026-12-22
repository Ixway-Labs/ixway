defmodule Ixway.Repo.Migrations.CreateTokenMeasurements do
  use Ecto.Migration

  # The L2 count_tokens memo (ADR-0028): one measured token count per
  # (content, tokenizer family, protocol), memoized forever. Cross-session
  # memoization is the economics — the same tool definitions ship to every
  # session on a machine, so the steady-state cost of a new session is
  # approximately zero API calls.
  #
  # A failed measurement is memoized too (`protocol: 'isolated-failed'`,
  # `tokens: -1`) and never retried: a component the endpoint 400s on will
  # 400 tomorrow, and retrying it forever is how an enricher becomes a
  # background bill.
  def change do
    create table(:token_measurements, primary_key: false) do
      add :content_hash, references(:content_blocks, column: :hash, type: :binary),
        primary_key: true

      add :tokenizer_family, :text, primary_key: true
      add :protocol, :text, primary_key: true

      add :tokens, :integer, null: false
      add :model, :text
      add :measured_at, :utc_datetime_usec, null: false
    end

    create constraint(:token_measurements, :token_measurements_protocol_known,
             check: "protocol IN ('isolated', 'isolated-failed')"
           )
  end
end
