defmodule Ixway.Repo.Migrations.AddCacheTruthDerivation do
  @moduledoc """
  Derives what the provider's prompt cache did with each request.

  Columns, not a JSONB bag, for the reason the waste migration gave: the
  class is grouped over in aggregate and an aggregate has to be able to read
  it. The detail map carries the numbers the class was read from (expected
  read, shortfall, gap against TTL, the break reason) so a single row is
  legible without re-deriving it.

  Nothing is backfilled. These are derived columns and `mix ixway.reingest
  --stale` is the repair path — the derive version is bumped in the same
  change, so every previously-derived row is already marked stale.
  """

  use Ecto.Migration

  def change do
    alter table(:gateway_requests) do
      # hit | cold_start | ttl_expiry | prefix_change | uncached | unknown.
      # NULL means not yet derived under version 5, never a class.
      add :cache_miss_class, :text
      add :cache_miss_detail, :map
      # Leading messages the provider already held, walked from the reported
      # cache read; NULL when nothing was read.
      add :frozen_floor_message_index, :integer
    end

    # The partition report groups a window by class.
    create index(:gateway_requests, [:requested_at, :cache_miss_class],
             name: :gateway_requests_cache_miss_class_index
           )
  end
end
