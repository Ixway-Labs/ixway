defmodule Ixway.Observe.VolatilePrefix do
  @moduledoc """
  Finds the things in a system prompt or tool definition that change between
  turns and bust the provider's prompt cache every time they do.

  A prefix carrying a session UUID, a fresh JWT, today's date, or a content
  hash is a standing cache miss the client pays for on every request — and
  unlike a compaction or a toolset change it is invisible in the prefix
  graph, because the client usually asserts the same bytes it asserted last
  turn *except* for the one token. Headroom's `CacheAligner` detected the
  same four shapes and then deliberately rewrote nothing; the rewrite path
  was removed as an invariant violation. This module detects and reports,
  nothing more.

  ## Parsers, not regex

  Each detector is the shape's own parser: `Ecto.UUID.cast/1` on exactly 36
  bytes (it also accepts a raw 16-byte binary, which a 16-letter word would
  satisfy), a hex-alphabet check at the three digest lengths, a JWT whose
  header segment base64url-decodes to a JSON object with `alg`, and
  `DateTime` / `NaiveDateTime` / `Date` parsing. The two known traps — a
  32-character dashless hex string is an MD5, not a UUID, and a dotted path
  segment is not a JWT — fall out of using the real parsers.

  Candidates are runs of the bytes those shapes are built from; anything
  else is a delimiter. The scanner never builds a token longer than the
  longest shape it is looking for, so a megabyte of prose costs one pass.
  """

  import Ecto.Query

  alias Ixway.Repo

  @type kind :: :uuid | :jwt | :iso8601 | :hex_hash

  @type finding :: %{
          kind: kind(),
          offset: non_neg_integer(),
          length: pos_integer(),
          value: String.t()
        }

  @hex_digest_lengths [32, 40, 64]
  @min_candidate 10

  @doc "Every volatile token in `content`, in byte order."
  @spec scan(content :: binary()) :: [finding()]
  def scan(content) when is_binary(content) do
    content
    |> candidates()
    |> Enum.flat_map(fn {offset, length} ->
      # Sentence punctuation shares the token alphabet ("…is 2026-08-20."),
      # so a run that fails as written is retried without its trailing
      # punctuation — once, never by searching inside the run.
      token =
        content
        |> binary_part(offset, length)
        |> String.trim_trailing(".")
        |> String.trim_trailing(":")

      case detect(token) do
        nil -> []
        kind -> [%{kind: kind, offset: offset, length: byte_size(token), value: token}]
      end
    end)
  end

  # Runs of token bytes with their starting offsets. One pass, accumulating
  # the current run's start and length rather than a sub-binary per byte.
  defp candidates(content), do: candidates(content, 0, nil, [])

  defp candidates(<<c, rest::binary>>, pos, run, acc)
       when c in ?0..?9 or c in ?a..?z or c in ?A..?Z or c in ~c(-_.:+) do
    run = if run, do: run, else: pos
    candidates(rest, pos + 1, run, acc)
  end

  defp candidates(<<_c, rest::binary>>, pos, nil, acc), do: candidates(rest, pos + 1, nil, acc)

  defp candidates(<<_c, rest::binary>> = at, pos, start, acc) do
    candidates(rest, pos + 1, nil, take(at, start, pos, acc))
  end

  defp candidates(<<>>, _pos, nil, acc), do: Enum.reverse(acc)
  defp candidates(<<>> = at, pos, start, acc), do: Enum.reverse(take(at, start, pos, acc))

  # Only the original binary is sliced, once per run, and only for runs long
  # enough to be any shape we know.
  defp take(_rest, start, pos, acc) when pos - start < @min_candidate, do: acc
  defp take(_rest, start, pos, acc), do: [{start, pos - start} | acc]

  defp detect(token) do
    cond do
      uuid?(token) -> :uuid
      hex_hash?(token) -> :hex_hash
      jwt?(token) -> :jwt
      iso8601?(token) -> :iso8601
      true -> nil
    end
  end

  # The nil and max UUIDs are sentinels — tool schemas use them as examples —
  # and a constant cannot be volatile.
  @uuid_sentinels ["00000000-0000-0000-0000-000000000000", "ffffffff-ffff-ffff-ffff-ffffffffffff"]

  defp uuid?(token) when byte_size(token) == 36 do
    String.downcase(token) not in @uuid_sentinels and match?({:ok, _}, Ecto.UUID.cast(token))
  end

  defp uuid?(_token), do: false

  defp hex_hash?(token) when byte_size(token) in @hex_digest_lengths do
    hex_only?(token)
  end

  defp hex_hash?(_token), do: false

  defp hex_only?(<<c, rest::binary>>) when c in ?0..?9 or c in ?a..?f or c in ?A..?F,
    do: hex_only?(rest)

  defp hex_only?(<<>>), do: true
  defp hex_only?(_other), do: false

  defp jwt?(token) do
    case String.split(token, ".") do
      [header, payload, signature]
      when header != "" and payload != "" and signature != "" ->
        with {:ok, json} <- Base.url_decode64(header, padding: false),
             {:ok, %{"alg" => _alg}} <- Jason.decode(json) do
          true
        else
          _not_a_jwt -> false
        end

      _other ->
        false
    end
  end

  defp iso8601?(token) when byte_size(token) == 10 do
    match?({:ok, _}, Date.from_iso8601(token))
  end

  defp iso8601?(token) when byte_size(token) >= 19 do
    match?({:ok, _, _}, DateTime.from_iso8601(token)) or
      match?({:ok, _}, NaiveDateTime.from_iso8601(token))
  end

  defp iso8601?(_token), do: false

  ## Session report

  @typedoc "One prefix block of a session that carries something volatile-shaped."
  @type volatile_block :: %{
          hash: binary(),
          section: String.t(),
          block_type: String.t(),
          status: :confirmed | :stable,
          requests: non_neg_integer(),
          variants: non_neg_integer(),
          findings: [finding()]
        }

  @doc """
  The session's system and tool-definition blocks that carry a
  volatile-shaped token, graded by whether the block actually varied.

  Shape is suspicion, not proof: the fixture corpus's only findings are
  example values inside tool schemas (`2024-01-01`), byte-identical on every
  turn. So each block is reported with how many distinct blocks were sent at
  its position **by the same agent** — `variants > 1` is `:confirmed`, the
  bust observed; `:stable` is a shape that never changed and cost nothing. A
  report that did not make that distinction would call every date in a tool
  description a cache bust.

  The unit is the agent, not the session, because a session's subagents each
  carry their own system prompt: the busiest observed session has 40 agents
  and 27 distinct `system[0]` blocks, but no agent sent more than 3. Counting
  across agents would report every subagent spawn as a volatile prefix.

  Blocks whose content was not retained cannot be scanned and are counted
  in `omitted`, never silently skipped.
  """
  @spec session_report(derived_session_id :: Ecto.UUID.t()) :: %{
          requests: non_neg_integer(),
          scanned: non_neg_integer(),
          omitted: non_neg_integer(),
          volatile: [volatile_block()]
        }
  def session_report(derived_session_id) do
    rows =
      Repo.all(
        # The input reconstruction (ADR-0146): the count is of requests that
        # sent each block, and a request stores only what its base did not.
        from rb in "request_input_blocks",
          join: r in "gateway_requests",
          on: r.id == rb.gateway_request_id,
          join: c in "content_blocks",
          on: c.hash == rb.block_hash,
          where: r.derived_session_id == type(^derived_session_id, :binary_id),
          where: rb.section in ["system", "tools"],
          group_by: [
            c.hash,
            rb.section,
            rb.block_index,
            r.derived_agent_id,
            c.block_type,
            c.content,
            c.content_omitted
          ],
          select: %{
            hash: c.hash,
            section: rb.section,
            block_index: rb.block_index,
            agent_id: r.derived_agent_id,
            block_type: c.block_type,
            content: c.content,
            omitted: c.content_omitted,
            requests: count(r.id, :distinct)
          }
      )

    # Distinct blocks one agent sent at one position.
    variants_by_agent =
      rows
      |> Enum.group_by(&{&1.agent_id, &1.section, &1.block_index})
      |> Map.new(fn {key, group} -> {key, group |> Enum.uniq_by(& &1.hash) |> length()} end)

    # One entry per block across the agents that carried it; its variants are
    # the worst any one agent showed.
    rows =
      rows
      |> Enum.group_by(&{&1.hash, &1.section, &1.block_index})
      |> Enum.map(fn {_key, [first | _] = group} ->
        variants =
          group
          |> Enum.map(&Map.fetch!(variants_by_agent, {&1.agent_id, &1.section, &1.block_index}))
          |> Enum.max()

        %{first | requests: Enum.sum(Enum.map(group, & &1.requests))}
        |> Map.put(:variants, variants)
        |> Map.delete(:agent_id)
      end)

    requests =
      Repo.aggregate(
        from(r in "gateway_requests",
          where: r.derived_session_id == type(^derived_session_id, :binary_id)
        ),
        :count
      )

    {scannable, omitted} = Enum.split_with(rows, &(not &1.omitted and is_binary(&1.content)))

    volatile =
      scannable
      |> Enum.flat_map(fn row ->
        case scan(row.content) do
          [] ->
            []

          findings ->
            [
              %{
                hash: row.hash,
                section: row.section,
                block_type: row.block_type,
                status: if(row.variants > 1, do: :confirmed, else: :stable),
                requests: row.requests,
                variants: row.variants,
                findings: findings
              }
            ]
        end
      end)
      |> Enum.sort_by(&{-&1.variants, -&1.requests})

    %{
      requests: requests,
      scanned: length(scannable),
      omitted: length(omitted),
      volatile: volatile
    }
  end
end
