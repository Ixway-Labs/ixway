defmodule Ixway.Repo.Migrations.AddVisibleSequenceHash do
  @moduledoc """
  The chained hash of a request's visible block sequence, written at
  settlement (`Ixway.Observe.Blocks.sequence_hashes/1`).

  A request's prefix parent is an earlier request whose sequence hash equals
  one of this request's proper-prefix hashes — found with one index probe
  (the next migration) rather than by reading the block sequences of the 50
  most recent requests sharing its first block, which stopped finding the
  parent under load once more than a few dozen sessions shared a key and a
  harness. NULL on rows settled before this column existed;
  `Ixway.Observe.PrefixGraph` keeps its sequence scan for those.
  """

  use Ecto.Migration

  def change do
    alter table(:gateway_requests) do
      add :visible_sequence_hash, :binary
    end
  end
end
