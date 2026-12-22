defmodule Mix.Tasks.Ixway.CallSignatures do
  @shortdoc "Fills content_blocks.call_sha256 over tool blocks stored before it existed"
  @moduledoc """
  The call-signature repair path.

  `Ixway.Observe.Blocks` computes `call_sha256` during the walk from the
  moment the column exists, and `Ixway.Observe.Blocks.Store` fills it in for
  any block a live session replays — history is re-sent every turn, so an
  active deployment heals itself within one more turn per session. What
  neither reaches is a block no session will send again, which on an
  established deployment is most of them.

      mix ixway.call_signatures            # every unsigned tool block
      mix ixway.call_signatures --dry-run  # count them, write nothing

  Recomputed from the block's own retained `content`, so it is exact rather
  than reconstructed — the same canonical map the hash was taken over, minus
  the provider's invocation id. A block whose content was never stored
  (`content_omitted`) or has since been forgotten cannot be signed, and is
  reported rather than skipped silently: `Ixway.Observe.Repetition` can only
  see the calls that carry one, and a coverage number is what says how much
  of the traffic it is speaking for.

  Idempotent: it writes only where `call_sha256` is null, so running it twice
  is a no-op the second time. It never touches the block hash — this is a
  second way to ask about a block, not a new identity for one.

  ## One Oban node, not two

  Like every dev-env Mix task this would otherwise be a second Oban node
  (AGENTS.md): it would start the configured queues, grab jobs it never meant
  to run, and leave them `executing` on exit. It switches the queues off
  before starting the app, the way `mix ixway.outputs.backfill` does.
  """

  use Mix.Task

  import Ecto.Query

  alias Ixway.Observe.{Blocks, ContentBlock}
  alias Ixway.Repo

  @switches [dry_run: :boolean, batch: :integer]
  @default_batch 2_000

  @impl Mix.Task
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: @switches)

    oban = Application.get_env(:ixway, Oban, [])
    Application.put_env(:ixway, Oban, Keyword.put(oban, :queues, false))
    Mix.Task.run("app.start")

    if opts[:dry_run], do: report_scope(), else: backfill(opts)
  end

  defp report_scope do
    {signable, unsignable} = counts()

    Mix.shell().info(
      "#{signable} unsigned tool block(s) would be signed; " <>
        "#{unsignable} cannot be, having no retained content"
    )
  end

  defp backfill(opts) do
    batch = opts[:batch] || @default_batch
    signed = stream_batches(batch, 0)
    {_signable, unsignable} = counts()

    Mix.shell().info("signed #{signed} tool block(s)")

    if unsignable > 0 do
      Mix.shell().info(
        "#{unsignable} tool block(s) have no retained content and cannot be signed; " <>
          "repetition findings do not cover them"
      )
    end
  end

  # Batched because a block's signature is recomputed in Elixir from its
  # content, so the rows have to come back — an established deployment holds
  # more tool blocks than belong in one list.
  defp stream_batches(batch, signed) do
    rows =
      Repo.all(
        from c in ContentBlock,
          where: is_nil(c.call_sha256) and not is_nil(c.content),
          where: c.block_type in ["tool_use", "tool_result"],
          limit: ^batch,
          select: %{hash: c.hash, block_type: c.block_type, content: c.content}
      )

    case rows do
      [] -> signed
      rows -> stream_batches(batch, signed + Enum.count(rows, &sign/1))
    end
  end

  defp sign(%{hash: hash, block_type: block_type, content: content}) do
    case Blocks.call_signature(block_type, Jason.decode!(content)) do
      nil ->
        false

      signature ->
        {1, _} =
          Repo.update_all(
            from(c in ContentBlock, where: c.hash == ^hash),
            set: [call_sha256: signature]
          )

        true
    end
  end

  defp counts do
    Repo.one(
      from c in ContentBlock,
        where: is_nil(c.call_sha256) and c.block_type in ["tool_use", "tool_result"],
        select: {
          filter(count(c.hash), not is_nil(c.content)),
          filter(count(c.hash), is_nil(c.content))
        }
    )
  end
end
