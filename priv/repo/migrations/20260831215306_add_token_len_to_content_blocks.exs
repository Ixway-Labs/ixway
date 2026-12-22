defmodule Ixway.Repo.Migrations.AddTokenLenToContentBlocks do
  use Ecto.Migration

  # ADR-0071. A block is content-addressed and heavily shared — one system
  # prompt appears in hundreds of thousands of requests — so a locally-counted
  # token length belongs here, computed once, rather than on the attribution
  # rows that read it.
  #
  # `tokenizer` records which vocabulary produced the count. A count is only
  # comparable to another count from the same vocabulary, so re-pointing at a
  # different repo or revision must read as "these rows were counted by
  # something else" rather than as a silent change of meaning.
  def change do
    alter table(:content_blocks, primary_key: false) do
      add :token_len, :integer
      add :tokenizer, :string
    end

    # The backfill's only question: which blocks still have bytes to count and
    # no count from the tokenizer in force. Partial, because the answer is
    # empty once a backfill has caught up and a full index would be dead
    # weight on a table this size.
    create index(:content_blocks, [:tokenizer],
             where: "token_len IS NULL AND content IS NOT NULL",
             name: :content_blocks_untokenized_index
           )
  end
end
