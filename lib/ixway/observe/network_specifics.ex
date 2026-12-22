defmodule Ixway.Observe.NetworkSpecifics do
  @moduledoc """
  What a network call asked for: a web search's query, domain filters and
  the sites its results came from, a fetch's URL and the question the agent
  asked of the page.

  Read from the reading stored at the block walk (`Ixway.Observe.ToolAsked`,
  `content_blocks.tool_asked`), which a deployment that keeps no bodies
  still has; for a block stored before that reading existed, from its
  retained content. It does not authorize access. The caller has already
  admitted the session with a content disclosure (the session page's mount
  gate), and the call ids are matched against that session here, so an id
  from another session reads nothing.

  ## What is shown of a URL

  Credentials (`user:pass@`) and the fragment are dropped, and each query
  value is masked (`?token=…`), so a signed link's secret is not put on the
  panel. The path is kept: it is what was fetched. A shell command is never
  read here, since its headers and flags can carry credentials; the call's
  own detail shows it behind the input toggle.
  """

  alias Ixway.Observe.ToolAsked
  alias Ixway.Repo

  @typedoc "What one call asked for. Absent fields are not known."
  @type t :: %{
          optional(:query) => String.t(),
          optional(:url) => String.t(),
          optional(:prompt) => String.t(),
          optional(:allowed_domains) => [String.t()],
          optional(:blocked_domains) => [String.t()],
          optional(:result_hosts) => [String.t()],
          optional(:result_count) => non_neg_integer()
        }

  @max_calls 200
  @text_chars 512
  @url_chars 2048
  @domains 20

  # The stored readings of the use and result blocks, and — only where the
  # use block has no reading's text and retention has not forgotten it —
  # the retained content's few named fields, each capped, projected in
  # PostgreSQL. `tool_use` and `server_tool_use` carry `input`; OpenAI's
  # hosted search (`web_search_call`) carries `action`.
  @sql """
  SELECT t.id::text,
         ua.tool_asked,
         ra.tool_asked,
         left(coalesce(b.body->'input'->>'query', b.body->'action'->>'query'), $3),
         left(coalesce(b.body->'input'->>'url', b.body->'action'->>'url'), $4),
         left(b.body->'input'->>'prompt', $3),
         CASE WHEN jsonb_typeof(b.body->'input'->'allowed_domains') = 'array'
              THEN b.body->'input'->'allowed_domains' END,
         CASE WHEN jsonb_typeof(b.body->'input'->'blocked_domains') = 'array'
              THEN b.body->'input'->'blocked_domains' END
  FROM tool_calls t
  LEFT JOIN content_blocks ua ON ua.hash = t.use_block_hash
  LEFT JOIN content_blocks ra
    ON ra.hash = t.result_block_hash AND ra.block_type = 'web_search_tool_result'
  LEFT JOIN LATERAL (
    SELECT CASE WHEN pg_input_is_valid(convert_from(cb.content, 'UTF8'), 'jsonb')
                THEN convert_from(cb.content, 'UTF8')::jsonb END AS body
    FROM content_blocks cb
    WHERE cb.hash = t.use_block_hash
      AND cb.block_type IN ('tool_use', 'server_tool_use', 'web_search_call')
      AND cb.content IS NOT NULL AND NOT cb.content_omitted
      AND cb.content_forgotten_at IS NULL
      AND NOT coalesce(ua.tool_asked ? 'text' OR ua.tool_asked ? 'forgotten', false)
  ) b ON true
  WHERE t.session_id = $1 AND t.id = ANY($2)
  """

  @doc """
  The specifics of up to #{@max_calls} of `session_id`'s calls, by call id.
  A call with nothing to show is absent from the map.
  """
  @spec for_calls(session_id :: Ecto.UUID.t(), call_ids :: [Ecto.UUID.t()]) ::
          %{Ecto.UUID.t() => t()}
  def for_calls(_session_id, []), do: %{}

  def for_calls(session_id, call_ids) do
    with {:ok, session} <- Ecto.UUID.dump(session_id),
         ids = call_ids |> Enum.take(@max_calls) |> Enum.flat_map(&dump/1),
         {:ok, %{rows: rows}} <-
           Repo.query(@sql, [session, ids, @text_chars, @url_chars], timeout: 5_000) do
      for [id, use_reading, result_reading | retained] <- rows,
          specifics = specifics(use_reading, result_reading, retained),
          specifics != %{},
          into: %{},
          do: {id, specifics}
    else
      _ -> %{}
    end
  end

  defp dump(id) do
    case Ecto.UUID.dump(id) do
      {:ok, binary} -> [binary]
      :error -> []
    end
  end

  defp specifics(use_reading, result_reading, [query, url, prompt, allowed, blocked]) do
    facts = reading(use_reading, "facts")
    text = reading(use_reading, "text")
    results = reading(result_reading, "facts")

    %{}
    |> put_text(:query, text["query"] || query)
    |> put_text(:url, text["url"] || (url && display_url(url)))
    |> put_text(:prompt, text["prompt"] || prompt)
    |> put_domains(:allowed_domains, facts["allowed_domains"] || allowed)
    |> put_domains(:blocked_domains, facts["blocked_domains"] || blocked)
    |> put_domains(:result_hosts, results["result_hosts"])
    |> put_count(:result_count, results["result_count"])
  end

  defp reading(%{} = column, key) do
    case column[key] do
      %{} = map -> map
      _other -> %{}
    end
  end

  defp reading(_column, _key), do: %{}

  defp put_text(map, _key, nil), do: map

  defp put_text(map, key, text) when is_binary(text) do
    case String.trim(text) do
      "" -> map
      trimmed -> Map.put(map, key, trimmed)
    end
  end

  defp put_text(map, _key, _other), do: map

  defp put_domains(map, key, [_ | _] = domains) do
    case domains |> Enum.filter(&is_binary/1) |> Enum.take(@domains) do
      [] -> map
      kept -> Map.put(map, key, kept)
    end
  end

  defp put_domains(map, _key, _domains), do: map

  defp put_count(map, key, n) when is_integer(n) and n > 0, do: Map.put(map, key, n)
  defp put_count(map, _key, _n), do: map

  @doc "A URL as the panel shows it (`Ixway.Observe.ToolAsked.display_url/1`)."
  @spec display_url(String.t()) :: String.t() | nil
  defdelegate display_url(url), to: ToolAsked
end
