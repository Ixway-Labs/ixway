defmodule Ixway.Repo.Migrations.UnknownDialectToolErrors do
  @moduledoc """
  Turns the `is_error = false` that Responses and Chat Completions tool
  results were given only because their wire has no error field into what
  it always was: unknown (ADR-0285).

  A result whose stored content follows an output convention
  `Ixway.Dialect.Responses.ToolOutcome` recognises gets that reading instead,
  so a genuine `Exit code: 0` stays `false` and a genuine failure becomes
  `true`. A result with no retained content, or with text in no recognised
  convention, becomes NULL. Anthropic results, and every row already `true`
  or NULL, are not touched. The dialect is the one the result's first
  carrying request was received in.

  `content_blocks.tool_is_error` for the same result blocks follows, so a
  later accretion from stored metadata (ADR-0278) reads the same answer.

  Batched by id outside a transaction; rerunning it is a no-op, because
  only rows still `false` are visited and a `false` verdict is left alone.
  Irreversible: the old `false` carried no information to restore.
  """

  use Ecto.Migration

  alias Ixway.Dialect.Responses.ToolOutcome

  @disable_ddl_transaction true
  @disable_migration_lock true

  @batch 1_000

  def up, do: backfill(<<0::128>>)

  def down, do: :ok

  defp backfill(after_id) do
    %{rows: rows} =
      repo().query!(
        """
        SELECT t.id, t.result_block_hash, c.content
        FROM tool_calls t
        JOIN messages m ON m.id = t.result_message_id
        JOIN gateway_requests g ON g.id = m.first_request_id
        LEFT JOIN content_blocks c ON c.hash = t.result_block_hash
        WHERE t.id > $1 AND t.is_error = false
          AND g.ingress_dialect IN ('responses', 'openai_chat')
        ORDER BY t.id
        LIMIT $2
        """,
        [after_id, @batch],
        timeout: :infinity
      )

    # Not a `for` filter: a `nil` verdict is a value to write, not a skip.
    changed =
      Enum.flat_map(rows, fn [id, hash, content] ->
        case verdict(content) do
          false -> []
          verdict -> [{id, hash, verdict}]
        end
      end)

    write(changed)

    case List.last(rows) do
      [last | _rest] -> backfill(last)
      nil -> :ok
    end
  end

  defp verdict(content) when is_binary(content) do
    case Jason.decode(content) do
      {:ok, %{"content" => output}} -> ToolOutcome.error?(output)
      _unreadable -> nil
    end
  end

  defp verdict(_omitted), do: nil

  defp write([]), do: :ok

  defp write(changed) do
    {ids, hashes, verdicts} =
      Enum.reduce(changed, {[], [], []}, fn {id, hash, verdict}, {ids, hashes, verdicts} ->
        {[id | ids], [hash | hashes], [verdict | verdicts]}
      end)

    repo().query!(
      """
      UPDATE tool_calls t SET is_error = d.verdict, updated_at = now()
      FROM unnest($1::uuid[], $2::boolean[]) AS d(id, verdict)
      WHERE t.id = d.id AND t.is_error = false
      """,
      [ids, verdicts],
      timeout: :infinity
    )

    repo().query!(
      """
      UPDATE content_blocks c SET tool_is_error = d.verdict
      FROM unnest($1::bytea[], $2::boolean[]) AS d(hash, verdict)
      WHERE c.hash = d.hash AND c.tool_is_error = false
      """,
      [hashes, verdicts],
      timeout: :infinity
    )
  end
end
