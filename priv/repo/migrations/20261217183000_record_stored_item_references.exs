defmodule Ixway.Repo.Migrations.RecordStoredItemReferences do
  use Ecto.Migration

  # A Responses client that stores its responses can resend its history
  # with each earlier output item replaced by an `item_reference` to that
  # item's id, and name no `previous_response_id`. Resolving a reference to
  # the request that produced the item needs the item ids each response
  # returned, and the id the later request referenced last.
  #
  # Nullable with no default: rows settled before this read NULL ("not
  # recorded"). Settlement bounds every value itself
  # (`Ixway.Observe.BoundedString`). Both stay outside the ledger hash chain:
  # they decide which earlier request this one continues, not what served
  # or what was billed.
  @columns [
    served_item_ids: {
      {:array, :text},
      "The ids of the output items a Responses response returned, in output order, from provider-authored bytes only. Bounded in count and length."
    },
    item_reference_id: {
      :text,
      "The id of the last item_reference input item a Responses request sent, verbatim and bounded. Never read from any other dialect."
    }
  ]

  def up do
    alter table(:gateway_requests) do
      for {column, {type, _comment}} <- @columns, do: add(column, type)
    end

    for {column, {_type, comment}} <- @columns do
      quoted = String.replace(comment, "'", "''")
      execute("COMMENT ON COLUMN gateway_requests.#{column} IS '#{quoted}'")
    end
  end

  def down do
    alter table(:gateway_requests) do
      for {column, _spec} <- @columns, do: remove(column)
    end
  end
end
