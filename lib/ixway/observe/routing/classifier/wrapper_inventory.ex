defmodule Ixway.Observe.Routing.Classifier.WrapperInventory do
  @moduledoc """
  A bounded inventory of leading XML-like tags in stored opening user blocks.

  Harness wrappers are discovered from recorded traffic, not guessed from a
  harness schema. This reader deliberately returns tag names and counts only:
  an audit is useful to an operator only if it can identify a candidate without
  repeating the user's prompt into logs. Candidates remain evidence, not
  projector rules, until somebody confirms the literal against the stored
  block that produced it (ADR-0089).
  """

  import Ecto.Query

  alias Ixway.Observe.{ContentBlock, Message, MessageBlock}
  alias Ixway.Repo

  @sample_cap 1_000

  @doc "The maximum number of opening user text blocks one audit reads."
  @spec sample_cap() :: pos_integer()
  def sample_cap, do: @sample_cap

  @doc """
  Returns audit notes for the bounded, optionally time-scoped inventory.

  The window applies to the opening message's recorded time. The query first
  selects one opening user message per agent, then reads the newest
  `sample_cap/0` text blocks in stable order. The coverage note says whether
  older opening blocks were omitted. Missing or unparsable retained content is
  counted as unknown coverage; it is never decoded into output.
  """
  @spec notes(DateTime.t() | nil) :: [{:note, String.t()}]
  def notes(since \\ nil) do
    {contents, capped?} =
      since
      |> opening_text_blocks()
      |> Repo.all()
      |> capped_sample()

    {tags, known, unknown} =
      Enum.reduce(contents, {%{}, 0, 0}, fn content, {tags, known, unknown} ->
        case leading_tag(content) do
          {:ok, nil} -> {tags, known + 1, unknown}
          {:ok, tag} -> {Map.update(tags, tag, 1, &(&1 + 1)), known + 1, unknown}
          :unknown -> {tags, known, unknown + 1}
        end
      end)

    coverage =
      {:note,
       "wrapper inventory coverage: #{known} known, #{unknown} unknown opening user text block(s); " <>
         coverage_scope(capped?)}

    tags
    |> Enum.sort_by(fn {tag, count} -> {-count, tag} end)
    |> Enum.map(fn {tag, count} -> {:note, "wrapper inventory tag <#{tag}>: #{count}"} end)
    |> then(&[coverage | &1])
  end

  defp capped_sample(contents) do
    {sample, remainder} = Enum.split(contents, @sample_cap)
    {sample, remainder != []}
  end

  defp coverage_scope(true) do
    "newest #{@sample_cap} sampled (capped; older opening blocks omitted)"
  end

  defp coverage_scope(false), do: "newest sample complete"

  # The inventory is intentionally one opening *message* per agent, rather
  # than the first message whose text projects as an ask. A wrapper-only
  # opening is the evidence this audit is meant to expose.
  defp opening_text_blocks(since) do
    opening_messages =
      from m in Message,
        where: m.role == "user",
        distinct: m.agent_id,
        order_by: [asc: m.agent_id, asc: m.seq],
        select: %{id: m.id, inserted_at: m.inserted_at}

    opening_messages =
      if since do
        from m in subquery(opening_messages), where: m.inserted_at >= ^since
      else
        opening_messages
      end

    from m in subquery(opening_messages),
      join: mb in MessageBlock,
      on: mb.message_id == m.id,
      join: c in ContentBlock,
      on: c.hash == mb.block_hash,
      where: c.block_type == "text",
      order_by: [desc: m.inserted_at, desc: m.id, asc: mb.position],
      # Fetch a sentinel so the audit can distinguish a complete sample from
      # a newest-first sample that omitted older openings.
      limit: ^(@sample_cap + 1),
      select: c.content
  end

  # JSON decoding is deliberately local and the result is reduced straight to
  # a tag. No caller can accidentally render the stored text from this API.
  defp leading_tag(nil), do: :unknown

  defp leading_tag(content) when is_binary(content) do
    case Jason.decode(content) do
      {:ok, %{"text" => text}} when is_binary(text) -> {:ok, tag_from(text)}
      _ -> :unknown
    end
  end

  defp tag_from(text) do
    case Regex.run(~r/^\s*<([A-Za-z][A-Za-z0-9_-]*)\b/, text) do
      [_, tag] -> tag
      nil -> nil
    end
  end
end
