defmodule Ixway.Efficiency.ToolLoading do
  @moduledoc """
  Read-time loading state of a request's tools section: which supplied
  definitions a provider loads eagerly, which it defers, and whether a
  tool-search tool is defined.

  Block-type metadata answers first. Tool-search entries (Anthropic
  `tool_search_tool_*`, OpenAI `tool_search`) carry their own `type`, so they
  are visible from `content_blocks.block_type` without any content. Only the
  `defer_loading` flag (also `default_config` / `configs` of an `mcp_toolset`
  and the `tools` of an OpenAI `namespace`) needs retained content, and that
  is projected to a handful of booleans inside PostgreSQL: bounded to 1 MiB per
  definition, never transferred as text, never logged.

  States, per tool and for the set:

    * `:eager` - every supplied definition is loaded with the request.
    * `:deferred` - at least one definition carries `defer_loading: true`.
    * `:tool_search_present` - a tool-search tool is defined. Which supplied
      definitions the provider loaded is then resolved only by discovery
      results, so the set is reported with its eager/deferred/unknown counts
      and `resolved?: false`.
    * `:unknown` - with a reason; never promoted to `:eager`. Reasons:
      `:content_restricted` (caller lacks content authority),
      `:content_unavailable` (omitted, forgotten or never stored),
      `:content_budget`, `:content_malformed`, `:incomplete_input`,
      `:transformed_request`, `:unsupported_dialect`, `:tool_budget`,
      `:not_visible`.
    * `:no_tools` (set only) - a complete, supported request with no tools
      section.

  Authority is the caller's, refreshed per read (`Efficiency.Scope`): requests
  outside the caller's current project and custody scope are `:not_visible`,
  and content is read only while `Scope.content?/1` holds. A shared block hash
  grants nothing. Reads are for already-stored requests; nothing here runs on
  the gateway request path.

  `classify/2`, `classify_definition/1` and `summarize/2` are pure.
  """
  import Ecto.Query

  alias Ixway.Efficiency.Scope
  alias Ixway.Query.Scope, as: QueryScope
  alias Ixway.Repo

  @request_limit 500
  @tool_limit 1000
  @content_limit 1_048_576
  # Stored ingress dialect names; `responses` is what the gateway writes.
  @dialects ~w(anthropic openai_chat responses openai_responses)

  @type state :: :eager | :deferred | :tool_search_present | :unknown
  @type reason ::
          :content_restricted
          | :content_unavailable
          | :content_budget
          | :content_malformed
          | :incomplete_input
          | :transformed_request
          | :unsupported_dialect
          | :tool_budget
          | :not_visible
  @type content :: {:ok, map()} | {:unavailable, reason()}
  @type tool :: %{
          required(:state) => state(),
          required(:reason) => reason() | nil,
          required(:partial) => boolean(),
          optional(:position) => non_neg_integer(),
          optional(:block_type) => String.t() | nil
        }
  @type summary :: %{
          state: state() | :no_tools,
          reason: reason() | nil,
          resolved?: boolean(),
          tool_search?: boolean(),
          counts: %{
            total: non_neg_integer(),
            eager: non_neg_integer(),
            deferred: non_neg_integer(),
            tool_search: non_neg_integer(),
            unknown: non_neg_integer()
          },
          tools: [tool()]
        }

  @doc "Whether a content block type is a tool-search tool (metadata only)."
  @spec tool_search_type?(block_type :: term()) :: boolean()
  def tool_search_type?("tool_search_tool_" <> _variant), do: true
  def tool_search_type?("tool_search"), do: true
  def tool_search_type?(_type), do: false

  @doc """
  Classifies one tools-section entry from its block type and content.

  `content` is `{:ok, flags}`, where `flags` is the definition (or a
  projection of it) read for `defer_loading`, or `{:unavailable, reason}`.
  A tool-search type needs no content.
  """
  @spec classify(block_type :: String.t() | nil, content()) :: tool()
  def classify(block_type, content) do
    cond do
      tool_search_type?(block_type) -> entry(:tool_search_present)
      match?({:unavailable, _reason}, content) -> entry(:unknown, elem(content, 1))
      block_type == "mcp_toolset" -> toolset(elem(content, 1))
      block_type == "namespace" -> namespace(elem(content, 1))
      true -> flat(elem(content, 1))
    end
  end

  @doc """
  Classifies a decoded wire definition, deriving its block type the way
  storage does (`type` when present, otherwise a function definition).
  """
  @spec classify_definition(definition :: term()) :: tool()
  def classify_definition(%{"type" => type} = definition) when is_binary(type),
    do: classify(type, {:ok, definition})

  def classify_definition(%{} = definition), do: classify("tool_def", {:ok, definition})
  def classify_definition(_other), do: entry(:unknown, :content_malformed)

  defp flat(%{"defer_loading" => true}), do: entry(:deferred)
  defp flat(%{"defer_loading" => value}) when value not in [false, nil], do: malformed()
  defp flat(%{}), do: entry(:eager)
  defp flat(_flags), do: malformed()

  # `default_config.defer_loading` applies to every tool of the server unless a
  # per-tool `configs` entry overrides it; a mix is deferred and partial.
  defp toolset(%{} = flags) do
    default = match?(%{"default_config" => %{"defer_loading" => true}}, flags)
    overrides = for %{} = config <- config_list(flags["configs"]), do: config["defer_loading"]
    off = Enum.count(overrides, &(&1 == false))
    on = Enum.count(overrides, &(&1 == true))

    cond do
      default and off == 0 -> entry(:deferred)
      default -> entry(:deferred, nil, true)
      on == 0 -> entry(:eager)
      true -> entry(:deferred, nil, true)
    end
  end

  defp toolset(_flags), do: malformed()

  defp namespace(%{} = flags) do
    children = for %{} = child <- config_list(flags["tools"]), do: child["defer_loading"] == true
    deferred = Enum.count(children, & &1)

    cond do
      deferred == 0 -> entry(:eager)
      deferred == length(children) -> entry(:deferred)
      true -> entry(:deferred, nil, true)
    end
  end

  defp namespace(_flags), do: malformed()

  # `configs` is a map on the wire and a list once projected; accept both.
  defp config_list(%{} = configs), do: Map.values(configs)
  defp config_list(list) when is_list(list), do: list
  defp config_list(_other), do: []

  defp malformed, do: entry(:unknown, :content_malformed)

  defp entry(state, reason \\ nil, partial \\ false),
    do: %{state: state, reason: reason, partial: partial}

  @doc """
  Summarizes classified tools for one request.

  `gate` is a request-level reason (`:transformed_request`,
  `:unsupported_dialect`, `:incomplete_input`, `:tool_budget`) that makes the
  whole set unknown regardless of the entries. Set precedence: gate, then
  tool search, then unknown entries, then deferred, then eager.
  """
  @spec summarize(tools :: [tool()], gate :: reason() | nil) :: summary()
  def summarize(tools, gate \\ nil) do
    counts = %{
      total: length(tools),
      eager: count(tools, :eager),
      deferred: count(tools, :deferred),
      tool_search: count(tools, :tool_search_present),
      unknown: count(tools, :unknown)
    }

    {state, reason} = set_state(tools, counts, gate)

    %{
      state: state,
      reason: reason,
      resolved?: state in [:eager, :deferred, :no_tools],
      tool_search?: counts.tool_search > 0,
      counts: counts,
      tools: tools
    }
  end

  defp count(tools, state), do: Enum.count(tools, &(&1.state == state))

  defp set_state(_tools, _counts, gate) when not is_nil(gate), do: {:unknown, gate}
  defp set_state([], _counts, nil), do: {:no_tools, nil}
  defp set_state(_tools, %{tool_search: n}, nil) when n > 0, do: {:tool_search_present, nil}

  defp set_state(tools, %{unknown: n}, nil) when n > 0,
    do: {:unknown, tools |> Enum.find(&(&1.state == :unknown)) |> Map.fetch!(:reason)}

  defp set_state(_tools, %{deferred: n}, nil) when n > 0, do: {:deferred, nil}
  defp set_state(_tools, _counts, nil), do: {:eager, nil}

  @doc """
  Reads the loading summary of each requested request under the caller's
  current scope.

  Returns `{:ok, %{request_id => summary}}`; every requested id appears, and
  those outside the caller's authority are `:unknown` / `:not_visible`. More
  than 500 ids are refused with `{:error, :too_many_requests}`.
  """
  @spec read(QueryScope.t(), project_id :: String.t(), request_ids :: [String.t()]) ::
          {:ok, %{String.t() => summary()}} | {:error, :too_many_requests}
  def read(_scope, _project_id, ids) when length(ids) > @request_limit,
    do: {:error, :too_many_requests}

  def read(%QueryScope{} = scope, project_id, ids) when is_list(ids) do
    ids = Enum.uniq(ids)
    content? = Scope.content?(scope)

    rows =
      scope
      |> Scope.requests(project_id)
      |> subquery()
      |> join(:left, [r], s in "block_sequences", on: s.gateway_request_id == r.id)
      |> where([r], r.id in ^ids)
      |> select([r, s], %{
        id: r.id,
        ingress_dialect: r.ingress_dialect,
        egress_path: r.egress_path,
        shape_outcome: r.shape_outcome,
        sequence_len: s.len,
        input_rows:
          fragment(
            "(SELECT count(*) FROM request_input_blocks WHERE gateway_request_id = ?)",
            r.id
          )
      })
      |> Repo.all(timeout: 5_000)
      |> Map.new(&{&1.id, &1})

    tools = tools(Map.keys(rows), content?)

    {:ok,
     Map.new(ids, fn id ->
       case rows[id] do
         nil -> {id, summarize([], :not_visible)}
         row -> {id, summarize(Map.get(tools, id, []), gate(row, tools[id]))}
       end
     end)}
  end

  defp gate(row, tools) do
    cond do
      row.egress_path != "passthrough" or row.shape_outcome == "shaped" -> :transformed_request
      row.ingress_dialect not in @dialects -> :unsupported_dialect
      not is_integer(row.sequence_len) or row.input_rows != row.sequence_len -> :incomplete_input
      length(tools || []) > @tool_limit -> :tool_budget
      true -> nil
    end
  end

  # The tools section of each request, in position order. Definitions are
  # decoded and projected to their loading flags in PostgreSQL; an oversized,
  # omitted or forgotten body is reported by reason, never guessed.
  @sql """
  WITH tools AS MATERIALIZED (
    SELECT i.gateway_request_id AS request_id, i.position, i.block_hash,
           row_number() OVER (PARTITION BY i.gateway_request_id ORDER BY i.position) AS n
    FROM request_input_blocks i
    WHERE i.gateway_request_id = ANY($1::uuid[]) AND i.section = 'tools'
  )
  SELECT t.request_id, t.position, c.block_type, c.content_omitted, c.content_forgotten_at,
         octet_length(c.content) AS content_bytes, jsonb_typeof(d.body) AS body_type,
         CASE WHEN jsonb_typeof(d.body) = 'object' THEN jsonb_strip_nulls(jsonb_build_object(
           'defer_loading', d.body->'defer_loading',
           'default_config', jsonb_build_object('defer_loading', d.body#>'{default_config,defer_loading}'),
           'configs', CASE WHEN jsonb_typeof(d.body->'configs') = 'object' THEN
             (SELECT jsonb_agg(jsonb_build_object('defer_loading', e.value->'defer_loading'))
              FROM jsonb_each(d.body->'configs') e) END,
           'tools', CASE WHEN jsonb_typeof(d.body->'tools') = 'array' THEN
             (SELECT jsonb_agg(jsonb_build_object('defer_loading', e->'defer_loading'))
              FROM jsonb_array_elements(d.body->'tools') e) END
         )) END AS flags
  FROM tools t
  LEFT JOIN content_blocks c ON c.hash = t.block_hash
  LEFT JOIN LATERAL (
    SELECT CASE WHEN $2::boolean AND NOT c.content_omitted AND c.content_forgotten_at IS NULL
                 AND c.content IS NOT NULL AND octet_length(c.content) <= #{@content_limit}
                 AND c.block_type NOT LIKE 'tool\\_search%'
                THEN CASE WHEN pg_input_is_valid(convert_from(c.content, 'UTF8'), 'jsonb')
                          THEN convert_from(c.content, 'UTF8')::jsonb END END AS body
  ) d ON true
  WHERE t.n <= #{@tool_limit + 1}
  ORDER BY t.request_id, t.position
  """

  defp tools([], _content?), do: %{}

  defp tools(request_ids, content?) do
    %{rows: rows} =
      Repo.query!(@sql, [Enum.map(request_ids, &Ecto.UUID.dump!/1), content?], timeout: 5_000)

    Enum.group_by(rows, &Ecto.UUID.load!(hd(&1)), &row_tool(&1, content?))
  end

  defp row_tool(
         [_id, position, block_type, omitted, forgotten, bytes, body_type, flags],
         content?
       ) do
    content =
      cond do
        tool_search_type?(block_type) -> {:ok, %{}}
        is_nil(block_type) -> {:unavailable, :content_unavailable}
        not content? -> {:unavailable, :content_restricted}
        true -> stored_content(omitted, forgotten, bytes, body_type, flags)
      end

    block_type
    |> classify(content)
    |> Map.merge(%{position: position, block_type: block_type})
  end

  # The retained definition's flags, once the caller may read content.
  defp stored_content(omitted, forgotten, bytes, _body_type, _flags)
       when omitted != false or forgotten != nil or is_nil(bytes),
       do: {:unavailable, :content_unavailable}

  defp stored_content(_omitted, _forgotten, bytes, _body_type, _flags)
       when bytes > @content_limit,
       do: {:unavailable, :content_budget}

  defp stored_content(_omitted, _forgotten, _bytes, "object", flags), do: {:ok, flags || %{}}

  defp stored_content(_omitted, _forgotten, _bytes, _body_type, _flags),
    do: {:unavailable, :content_malformed}
end
