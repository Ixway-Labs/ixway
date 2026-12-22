defmodule Ixway.Repo.Migrations.RecordPreviousResponseLink do
  use Ecto.Migration

  # A Responses request that continues stored server-side state names
  # the response it continues (`previous_response_id`) and resends none of
  # it, so it shares no content prefix with the request it extends. The
  # prefix graph links it through the earlier request's `served_response_id`
  # instead, and records which kind of edge it found in `prefix_link`.
  #
  # Nullable with no default: rows settled before this read NULL ("not
  # recorded"). Text, because settlement bounds the value itself
  # (`Ixway.Observe.BoundedString`). Both stay outside the ledger hash chain:
  # neither says what served or what was billed.
  @columns [
    previous_response_id:
      "The previous_response_id a Responses request sent (stored server-side state), verbatim and bounded. Never read from any other dialect.",
    prefix_link:
      "How prefix_parent_id was found: content (a strict block prefix) or previous_response (the parent's served_response_id). NULL with no parent, or derived before continuations were linked."
  ]

  def up do
    alter table(:gateway_requests) do
      for {column, _comment} <- @columns, do: add(column, :text)
    end

    for {column, comment} <- @columns do
      quoted = String.replace(comment, "'", "''")
      execute("COMMENT ON COLUMN gateway_requests.#{column} IS '#{quoted}'")
    end
  end

  def down do
    alter table(:gateway_requests) do
      for {column, _comment} <- @columns, do: remove(column)
    end
  end
end
