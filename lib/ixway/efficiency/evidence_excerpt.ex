defmodule Ixway.Efficiency.EvidenceExcerpt do
  @moduledoc """
  Bounded readable text from a retained canonical tool result, or a retained
  tool definition's name and description.

  Internal projection only: this module does not authorize access. Callers must
  first authorize the specific occurrence and its content under current custody,
  disclosure and retention rules. A shared block hash grants no authority.

  JSON projection stays in PostgreSQL. Only the first 32 parts are inspected;
  each text part and the combined projection are capped before transfer. The
  final excerpt is at most 8192 UTF-8 bytes. Stored content is never rewritten.
  """

  alias Ixway.Repo

  @max_bytes 8192
  @input_bytes 4096
  @sql """
  WITH decoded AS MATERIALIZED (
    SELECT CASE WHEN pg_input_is_valid(convert_from(content, 'UTF8'), 'jsonb')
                THEN convert_from(content, 'UTF8')::jsonb END AS body
    FROM content_blocks
    WHERE hash = $1 AND block_type = 'tool_result' AND content IS NOT NULL
      AND NOT content_omitted AND content_forgotten_at IS NULL
  ), contents AS MATERIALIZED (
    SELECT CASE jsonb_typeof(body->'content')
             WHEN 'string' THEN jsonb_build_array(body->'content')
             WHEN 'array' THEN body->'content'
             ELSE '[]'::jsonb
           END AS items,
           coalesce(jsonb_typeof(body->'content') NOT IN ('string', 'array'), true) AS unsupported
    FROM decoded WHERE body->>'type' = 'tool_result'
  ), parts AS (
    SELECT n, CASE
      WHEN jsonb_typeof(items->n) = 'string' THEN items->>n
      WHEN items->n->>'type' IN ('text', 'output_text')
       AND jsonb_typeof(items->n->'text') = 'string' THEN items->n->>'text'
      END AS text
    FROM contents CROSS JOIN LATERAL generate_series(0, least(jsonb_array_length(items), 32)-1) n
  ), projected AS (
    SELECT string_agg(substring(text from 1 for 8193), E'\\n' ORDER BY n) AS text,
           coalesce(bool_or(octet_length(text) > 8192), false) AS part_truncated,
           coalesce(bool_or(text IS NULL), false) AS non_text
    FROM parts
  )
  SELECT substring(projected.text from 1 for 8193),
         jsonb_array_length(contents.items) > 32 OR projected.part_truncated
           OR coalesce(octet_length(projected.text) > 8192, false),
         contents.unsupported OR projected.non_text
  FROM contents CROSS JOIN projected
  """

  # A definition's input schema is structure, not prose; only its name and
  # description are projected, so the schema counts as omitted non-text.
  @definition_sql """
  WITH decoded AS MATERIALIZED (
    SELECT CASE WHEN pg_input_is_valid(convert_from(content, 'UTF8'), 'jsonb')
                THEN convert_from(content, 'UTF8')::jsonb END AS body
    FROM content_blocks
    WHERE hash = $1 AND block_type = 'tool_def' AND content IS NOT NULL
      AND NOT content_omitted AND content_forgotten_at IS NULL
  ), projected AS (
    SELECT concat_ws(E'\n\n',
             substring(body->>'name' from 1 for 256),
             substring(body->>'description' from 1 for 8193)) AS text,
           body ? 'input_schema' AS has_schema
    FROM decoded WHERE body IS NOT NULL
  )
  SELECT substring(text from 1 for 8193), coalesce(octet_length(text) > 8192, false), has_schema
  FROM projected
  """

  # A call's arguments: the `input` of a retained `tool_use` block, as compact
  # JSON text. Still an internal projection; the caller resolves the hash from
  # an authorized, session-owned call.
  @input_sql """
  WITH decoded AS MATERIALIZED (
    SELECT CASE WHEN pg_input_is_valid(convert_from(content, 'UTF8'), 'jsonb')
                THEN convert_from(content, 'UTF8')::jsonb END AS body
    FROM content_blocks
    WHERE hash = $1 AND block_type = 'tool_use' AND content IS NOT NULL
      AND NOT content_omitted AND content_forgotten_at IS NULL
  ), projected AS (
    SELECT (body->'input')::text AS text FROM decoded WHERE body ? 'input'
  )
  SELECT substring(text from 1 for 4097), octet_length(text) > 4096
  FROM projected
  """

  @doc """
  The arguments of a retained `tool_use` block as bounded text (at most 4096
  UTF-8 bytes), or `nil` when the block is not retained. Internal projection:
  authorize the occurrence first.
  """
  @spec read_tool_input(binary()) :: %{text: binary(), truncated: boolean()} | nil
  def read_tool_input(hash) when is_binary(hash) and byte_size(hash) == 32 do
    case Repo.query(@input_sql, [hash], timeout: 5_000, mode: query_mode()) do
      {:ok, %{rows: [[text, truncated]]}} when is_binary(text) ->
        clamped = clamp(text, @input_bytes)
        %{text: clamped, truncated: truncated or byte_size(clamped) < byte_size(text)}

      _ ->
        nil
    end
  end

  def read_tool_input(_hash), do: nil

  @doc "Looks up a bounded excerpt by block hash when readable evidence remains."
  @spec read(binary()) ::
          %{text: binary() | nil, truncated: boolean(), non_text_omitted: boolean()} | nil
  def read(hash) when is_binary(hash) and byte_size(hash) == 32 do
    excerpt(Repo.query(@sql, [hash], timeout: 5_000, mode: query_mode())) ||
      excerpt(Repo.query(@definition_sql, [hash], timeout: 5_000, mode: query_mode()))
  end

  def read(_hash), do: nil

  defp excerpt({:ok, %{rows: [[text, truncated, non_text]]}}),
    do: %{text: clamp(text), truncated: truncated, non_text_omitted: non_text}

  defp excerpt(_result), do: nil

  # A savepoint protects a caller's open transaction from a failed read, but
  # Postgres refuses SAVEPOINT outside a transaction block, so a plain read
  # (every page load) must not ask for one.
  defp query_mode, do: if(Repo.in_transaction?(), do: :savepoint, else: :transaction)

  defp clamp(nil), do: nil
  defp clamp(text), do: clamp(text, @max_bytes)
  defp clamp(text, max) when byte_size(text) <= max, do: text
  defp clamp(text, max), do: text |> binary_part(0, max) |> valid_prefix()

  defp valid_prefix(text) do
    if String.valid?(text),
      do: text,
      else: text |> binary_part(0, byte_size(text) - 1) |> valid_prefix()
  end
end
