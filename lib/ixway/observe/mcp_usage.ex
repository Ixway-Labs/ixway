defmodule Ixway.Observe.MCPUsage do
  @moduledoc """
  MCP servers in use across the organization, and in one session.

  Every number is read from logical tool calls (what an agent actually called)
  and the tool-definition attributions `Ixway.Observe.Composition` already
  measures (what each server costs to carry). Server, tool and transport come
  from `Ixway.Observe.ToolSource`, applied to the stored name at read time,
  so the whole history is classified by today's rules.

  ## Placement and filters

  A tool call has no timestamp of its own. It is placed by the request that
  first carried its use half (`messages.first_request_id`), the same rule
  `Composition.tool_detail/2` uses, so the page's `Ixway.Query.Filter`
  (window, key, person, unit) narrows calls exactly as it narrows requests.
  An unplaceable call falls outside a bounded window.

  ## Operations, not wire calls

  Calls are read from `Ixway.Observe.LogicalToolCall`, excluding a wire call
  whose program produced nested calls (`has_nested`). Codex in code mode
  sends one `exec` tool whose program calls MCP tools
  (`tools.mcp__<server>__<tool>(…)`, ADR-0285); counted at the wire, every
  such call reads as the built-in `exec` and no server appears. Its nested
  rows are the operations, carrying the parent's messages for placement, so
  each counts once and the program that carried them is not counted again.
  An `exec` whose program named no call stays a built-in call.

  A code-mode harness can also find MCP tools by tool search instead of
  sending their definitions, so a server can have calls and no definition
  tokens.

  ## Two reads, one classification

    * **Totals by name** group every call by harness, name and use-block
      type. They are small (one row per distinct tool) and give the
      built-in/MCP split.
    * **MCP per session** repeats the read only for names that can be MCP,
      grouped by session and the carrying request's identity, so a server's
      sessions and people are distinct counts rather than sums of per-tool
      counts. People resolve through `Ixway.Org.resolve/2`; a call nobody
      maps to counts toward no person.

  Definition tokens are `Composition.breakdown/1`'s `tool_defs` children,
  classified without a harness: they are what the server's definitions cost
  in context whether or not anything was called.

  ## Declared servers, and one identity per reach (ADR-0296)

  A request can declare remote servers to its provider (Anthropic
  `mcp_servers[]`, a Responses `mcp` tool), which settlement keeps in
  `request_mcp_servers` (`Ixway.Observe.MCPDeclarations`). Those are read
  through the request that declared them, so the same filter places them,
  and a server declared but never called still has a row.

  A server the **provider** reaches is not the client-configured server that
  happens to share its label, so a row's identity is where it is reached
  from, not its name alone:

    * provider-reached, by URL — `(provider, origin, label)`; one origin
      serving several labels (a hosted aggregator) stays several rows;
    * provider-reached connector — `(provider, connector_id)`;
    * provider-reached tunnel — `(provider, "tunnel", label)`;
    * named only, a client-side server — its label, as before.

  A provider-executed call (`mcp_tool_use`, `mcp_call`) takes the identity of
  the declaration with its label on the request that carried it, or
  `(provider, nil, label)` when none was recorded (history before
  declarations were kept). A label match alone never merges a provider row
  with a client one. Labels compare case-insensitively.

  Name-only rows keep their key (`server_key/1`: the label, or
  `unnamed:<origin>`), so `/agents/mcp-servers/github` still opens the
  client-side `github`. Other rows go by `~<provider>-<digest>`; `~` is in no
  dialect's tool-name grammar, so the two never collide. `server/3` names the
  rows that share a label as `related`.

  Declared is not connected: only a provider's calls prove it reached the
  server. Each connection row names its source — `provider_declared` (a
  request field the provider acts on), `client_reported` (Codex telemetry)
  or `name_inferred` (the tool name) — and a URL origin's address scope
  (loopback, private, public; `Ixway.Observe.NetworkTargets.scope/1`).
  """

  import Ecto.Query

  alias Ixway.Gateway.Key

  alias Ixway.Observe.{
    Composition,
    ContentBlock,
    LogicalToolCall,
    Message,
    NetworkTargets,
    RequestMCPServer,
    RequestRecord,
    Session,
    TokenAttribution,
    ToolCallOutcome
  }

  alias Ixway.Observe.NetworkTargets.Address
  alias Ixway.Observe.{Spend, ToolSource}
  alias Ixway.Org
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @typedoc "One tool of a server."
  @type tool_row :: %{
          tool: String.t(),
          name: String.t(),
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          sessions: non_neg_integer(),
          definition_tokens: non_neg_integer(),
          offered?: boolean(),
          last_at: DateTime.t() | nil
        }

  @typedoc "One MCP server, its tools largest-first."
  @type server_row :: %{
          key: String.t(),
          server: String.t() | nil,
          label: String.t(),
          origin: String.t(),
          transport: String.t(),
          naming: String.t() | nil,
          reach: String.t(),
          provider: String.t() | nil,
          declared_requests: non_neg_integer(),
          last_declared_at: DateTime.t() | nil,
          connections: [connection_row()],
          harnesses: [String.t()],
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          sessions: non_neg_integer(),
          people: non_neg_integer(),
          definition_tokens: non_neg_integer(),
          definitions: definitions(),
          tools_offered: non_neg_integer(),
          tools_called: non_neg_integer(),
          names: [String.t()],
          first_at: DateTime.t() | nil,
          last_at: DateTime.t() | nil,
          tools: [tool_row()]
        }

  @typedoc """
  How a server's definitions reached the model: `"sent"` when any tool's
  definition rode a request's tool list, `"on_demand"` when tools were
  called but no definition was ever sent (a code-mode program reads them
  inside its sandbox, or tool search loads them), `"none"` otherwise.
  """
  @type definitions :: String.t()

  @typedoc "Calls by kind of tool, overall and per harness."
  @type split :: %{
          kind: String.t(),
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          by_harness: %{String.t() => non_neg_integer()}
        }

  @type report :: %{
          servers: [server_row()],
          split: [split()],
          totals: %{
            servers: non_neg_integer(),
            mcp_calls: non_neg_integer(),
            tool_calls: non_neg_integer(),
            mcp_errors: non_neg_integer(),
            sessions: non_neg_integer(),
            people: non_neg_integer(),
            definition_tokens: non_neg_integer(),
            remote: non_neg_integer(),
            unknown_transport: non_neg_integer(),
            declared: non_neg_integer()
          }
        }

  @typedoc """
  One MCP call of a session: its tool, and the wire call that carried it
  (`call_id`). A code-mode program's call is carried by its program
  (`nested?`), so `call_id` names the program's call.
  """
  @type call_ref :: %{tool: String.t(), call_id: Ecto.UUID.t(), nested?: boolean()}

  @typedoc """
  The same rows for one session (no people, no definitions), and each
  server's calls by `server_key/1`.
  """
  @type session_report :: %{
          servers: [server_row()],
          split: [split()],
          calls: %{String.t() => [call_ref()]}
        }

  # A name only one of these can be MCP: the prefixes every convention
  # starts with, Cline's two tools, and any name in an OpenCode session or
  # on a provider-executed block. Everything else is a built-in or function
  # and never needs the per-session read.
  @candidate_sql """
  (? LIKE 'mcp\\_%' OR ? LIKE 'mcp-%' OR ? IN ('use_mcp_tool', 'access_mcp_resource')
   OR ? = 'opencode' OR ? IN ('mcp_tool_use', 'mcp_call'))
  """

  @doc """
  The organization's MCP servers in the filter's scope, largest by calls.

  `opts[:mapping]` supplies an `Ixway.Org` mapping (default
  `Org.global_mapping/0`); `opts[:definitions]` supplies the `tool_defs`
  children to skip re-reading the composition (tests, or a page that has
  already read it).
  """
  @spec report(Filter.t(), opts :: keyword()) :: report()
  def report(%Filter{} = filter, opts \\ []) do
    mapping = Keyword.get_lazy(opts, :mapping, &Org.global_mapping/0)
    definitions = Keyword.get_lazy(opts, :definitions, fn -> definitions(filter) end)

    totals_rows = filter |> placed() |> totals_query() |> Repo.all()
    session_rows = filter |> placed() |> per_session_query() |> Repo.all()
    declared = declarations(filter)

    servers = servers(session_rows, definitions, declared, mapping)
    split = split(totals_rows)

    %{
      servers: servers,
      split: split,
      totals: totals(servers, split, session_rows, definitions, mapping)
    }
  end

  @doc """
  One session's MCP servers and its built-in/MCP split, from its calls.
  Not placed by request: a session's calls are its own whatever the window.
  """
  @spec session(Ecto.UUID.t()) :: session_report()
  def session(session_id) do
    base =
      from(t in LogicalToolCall,
        as: :call,
        join: s in Session,
        as: :session,
        on: s.id == t.session_id,
        left_join: cb in ContentBlock,
        as: :use_block,
        on: cb.hash == t.use_block_hash,
        left_join: m in Message,
        on: m.id == t.use_message_id,
        left_join: r in RequestRecord,
        as: :request,
        on: r.id == type(m.first_request_id, :binary_id),
        # As `placed/1`: a call seen only by its result (its use half was
        # never in a thread) has no name, so no source to classify.
        where: t.session_id == ^session_id and not is_nil(t.tool_name) and not t.has_nested
      )

    %{
      servers: base |> per_session_query() |> Repo.all() |> servers([], [], nil),
      split: base |> totals_query() |> Repo.all() |> split(),
      calls: base |> call_refs_query() |> Repo.all() |> call_refs()
    }
  end

  defp call_refs_query(query) do
    from([call: t, session: s, use_block: cb] in candidates(query),
      select: %{
        id: type(t.id, Ecto.UUID),
        parent_id: type(t.parent_id, Ecto.UUID),
        tool_name: t.tool_name,
        harness: s.harness,
        block_type: cb.block_type
      }
    )
    |> with_declared()
    |> select_declared()
  end

  # Classified exactly as `servers/3` classifies the grouped rows, so a
  # server's calls here are the calls its row counted.
  defp call_refs(rows) do
    for row <- rows,
        source = ToolSource.classify(row.tool_name, row.harness, row.block_type),
        ToolSource.mcp?(source),
        reduce: %{} do
      acc ->
        ref = %{
          tool: source.tool,
          call_id: row.parent_id || row.id,
          nested?: not is_nil(row.parent_id)
        }

        Map.update(acc, row_key(row), [ref], &[ref | &1])
    end
  end

  @typedoc "A person who called the server; `id` nil gathers calls nobody maps to."
  @type person_row :: %{
          id: Ecto.UUID.t() | nil,
          name: String.t() | nil,
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          sessions: non_neg_integer(),
          last_at: DateTime.t() | nil
        }

  @typedoc "A session that called the server."
  @type session_row :: %{
          id: Ecto.UUID.t(),
          harness: String.t() | nil,
          person: String.t() | nil,
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          tools: [String.t()],
          last_at: DateTime.t() | nil
        }

  @typedoc """
  What one tool's results cost: `result_tokens` the first time each result
  was sent, `carried_tokens` across every request that carried it.
  """
  @type result_row :: %{result_tokens: non_neg_integer(), carried_tokens: non_neg_integer()}

  @typedoc "A host the server's own tools reached, by the URL a call passed."
  @type endpoint_row :: %{
          host: String.t() | nil,
          category: String.t(),
          confidence: String.t(),
          tool: String.t(),
          calls: non_neg_integer()
        }

  @typedoc """
  How the server is reached, and who says so (`source`):

    * `"provider_declared"` — a request declared it to `provider`, which
      acts on the field. `requests` declared it; `calls` are the provider's
      own calls to it, the only proof it was reached.
    * `"client_reported"` — the harness's telemetry named the transport of
      `calls` (Codex): `origin` is `"stdio"` or the configured URL's origin.
    * `"name_inferred"` — only the tool names speak; `transport` is
      `ToolSource`'s reading (`remote`, `local`, `unknown`).

  `transport` is `url`, `connector`, `tunnel`, `stdio`, or the inferred
  reading. `scope` places the origin: `loopback`, `private`, `public` or
  `unknown`; a tunnel is private, a connector public, stdio loopback, and an
  inferred row has none.
  """
  @type connection_row :: %{
          source: String.t(),
          provider: String.t() | nil,
          origin: String.t() | nil,
          connector_id: String.t() | nil,
          transport: String.t() | nil,
          auth_mode: String.t() | nil,
          scope: String.t() | nil,
          calls: non_neg_integer(),
          requests: non_neg_integer() | nil,
          last_at: DateTime.t() | nil
        }

  @typedoc "Another row with the same label, reached another way."
  @type related_row :: %{
          key: String.t(),
          label: String.t(),
          reach: String.t(),
          provider: String.t() | nil
        }

  @type server_detail :: %{
          server: server_row(),
          results: %{String.t() => result_row()},
          people: [person_row()],
          sessions: [session_row()],
          endpoints: [endpoint_row()],
          connections: [connection_row()],
          related: [related_row()]
        }

  @doc """
  One server's detail under the filter: its row as `report/2` builds it,
  each tool's result tokens, who called it, the sessions that did, the
  hosts its browser or fetch tools were sent to, and the connections the
  harness reported for its calls. `key` is the row's `:key`.
  `nil` when nothing in scope names the server.

  Result tokens are the attributions of each call's result block. A
  code-mode program returns one result for all its calls, so each call
  takes an even share of it.
  """
  @spec server(Filter.t(), key :: String.t(), opts :: keyword()) :: server_detail() | nil
  def server(%Filter{} = filter, key, opts \\ []) when is_binary(key) do
    mapping = Keyword.get_lazy(opts, :mapping, &Org.global_mapping/0)
    definitions = Keyword.get_lazy(opts, :definitions, fn -> definitions(filter) end)

    all_rows = filter |> placed() |> per_session_query() |> Repo.all()
    all_declared = declarations(filter)
    rows = Enum.filter(all_rows, &(row_key(&1) == key))
    declared = Enum.filter(all_declared, &(declared_key(&1) == key))

    offered =
      Enum.filter(definitions, fn definition ->
        source = ToolSource.classify(definition.name)
        ToolSource.mcp?(source) and server_key(source) == key
      end)

    case servers(rows, offered, declared, mapping) do
      [server] ->
        %{
          server: server,
          results: results(filter, key),
          people: people_rows(rows, mapping),
          sessions: session_rows(rows, mapping),
          endpoints: endpoints(filter, key),
          connections: with_reported(server.connections, reported_connections(filter, key)),
          related: related_rows(all_rows, all_declared, key, server.label)
        }

      [] ->
        nil
    end
  end

  # Telemetry states the transport of the calls it covered; the names speak
  # only for the rest. Declared first, then reported, then inferred.
  defp with_reported(connections, []), do: connections

  defp with_reported(connections, reported) do
    {inferred, stated} = Enum.split_with(connections, &(&1.source == "name_inferred"))
    covered = sum(reported, :calls)

    rest =
      for row <- inferred, row.calls > covered, do: %{row | calls: row.calls - covered}

    stated ++ reported ++ rest
  end

  @doc """
  The rows under the filter that share `key`'s label but are reached another
  way: where a saved link to a name-only server sends a reader whose server
  turned out to be provider-reached. `[]` when none.
  """
  @spec related(Filter.t(), key :: String.t()) :: [related_row()]
  def related(%Filter{} = filter, key) when is_binary(key) do
    rows = filter |> placed() |> per_session_query() |> Repo.all()
    related_rows(rows, declarations(filter), key, key)
  end

  defp related_rows(_rows, _declared, "unnamed:" <> _origin, _label), do: []

  defp related_rows(rows, declared, key, label) do
    label = normalize(label)

    called =
      for row <- rows,
          source = classify(row),
          ToolSource.mcp?(source),
          identity = row_identity(source, row),
          do: {identity, display_label(identity, source, row)}

    named = for row <- declared, do: {declared_identity(row), row.label}

    (called ++ named)
    |> Enum.filter(fn {identity, _label} -> identity_label(identity) == label end)
    |> Enum.uniq_by(fn {identity, _label} -> key_of(identity) end)
    |> Enum.reject(fn {identity, _label} -> key_of(identity) == key end)
    |> Enum.map(fn {identity, row_label} ->
      %{
        key: key_of(identity),
        label: row_label || label,
        reach: reach(identity),
        provider: identity_provider(identity)
      }
    end)
    |> Enum.sort_by(&{&1.reach, &1.provider || "", &1.key})
  end

  defp classify(row), do: ToolSource.classify(row.tool_name, row.harness, row.block_type)

  defp row_key(row) do
    source = classify(row)
    if ToolSource.mcp?(source), do: key_of(row_identity(source, row))
  end

  defp declared_key(row), do: key_of(declared_identity(row))

  # Where a called row's server is reached from. A provider-executed call
  # takes the declaration with its label on the carrying request
  # (`with_declared/1`); without one, its origin is unknown but its reach is
  # still the provider's.
  defp row_identity(source, row) do
    case {provider_of(row.block_type), source.server} do
      {provider, server} when is_binary(provider) and is_binary(server) ->
        reached(provider, %{
          origin: Map.get(row, :declared_origin),
          connector_id: Map.get(row, :declared_connector_id),
          transport: Map.get(row, :declared_transport),
          label: Map.get(row, :declared_label) || server
        })

      _named ->
        {:named, server_key(source)}
    end
  end

  defp declared_identity(row), do: reached(row.provider, row)

  defp reached(provider, %{transport: "connector", connector_id: id}) when is_binary(id),
    do: {:connector, provider, id}

  defp reached(provider, %{transport: "tunnel", label: label}),
    do: {:tunnel, provider, normalize(label)}

  defp reached(provider, %{origin: origin, label: label}),
    do: {:remote, provider, origin, normalize(label)}

  defp provider_of("mcp_tool_use"), do: "anthropic"
  defp provider_of("mcp_call"), do: "openai"
  defp provider_of(_block_type), do: nil

  defp normalize(nil), do: nil
  defp normalize(label), do: label |> String.trim() |> String.downcase()

  # The route key: a name-only server keeps its historical key, any other
  # identity a digest under `~<provider>-`, a prefix no label can take.
  defp key_of({:named, key}), do: key

  defp key_of(identity) do
    parts = identity |> Tuple.to_list() |> Enum.map(&to_string(&1 || ""))
    <<digest::binary-size(8), _rest::binary>> = :crypto.hash(:sha256, Enum.join(parts, <<0>>))

    "~" <> identity_provider(identity) <> "-" <> Base.encode16(digest, case: :lower)
  end

  defp identity_provider({:named, _key}), do: nil
  defp identity_provider(identity), do: elem(identity, 1)

  defp identity_label({:named, key}), do: normalize(key)
  defp identity_label({:connector, _provider, _id}), do: nil
  defp identity_label({:tunnel, _provider, label}), do: label
  defp identity_label({:remote, _provider, _origin, label}), do: label

  defp reach({:named, _key}), do: "client"
  defp reach(_identity), do: "provider"

  defp display_label({:named, _key}, source, _row), do: source.label
  defp display_label(_identity, source, row), do: Map.get(row, :declared_label) || source.server

  defp candidates(query) do
    from([call: t, session: s, use_block: cb] in query,
      where:
        fragment(@candidate_sql, t.tool_name, t.tool_name, t.tool_name, s.harness, cb.block_type)
    )
  end

  defp results(filter, key) do
    calls =
      filter
      |> placed()
      |> candidates()
      |> where([call: t], not is_nil(t.result_block_hash))
      |> select([call: t, session: s, use_block: cb], %{
        tool_name: t.tool_name,
        harness: s.harness,
        block_type: cb.block_type,
        hash: t.result_block_hash,
        parent_id: t.parent_id
      })
      |> with_declared()
      |> select_declared()
      |> Repo.all()
      |> Enum.filter(&(row_key(&1) == key))

    siblings = siblings(calls)
    tokens = block_tokens(calls)

    calls
    |> Enum.group_by(&ToolSource.classify(&1.tool_name, &1.harness, &1.block_type).tool)
    |> Map.new(fn {tool, tool_calls} ->
      shares =
        Enum.map(tool_calls, fn call ->
          share = 1 / Map.get(siblings, call.parent_id, 1)
          %{first: first, carried: carried} = Map.get(tokens, call.hash, %{first: 0, carried: 0})
          {first * share, carried * share}
        end)

      {tool,
       %{
         result_tokens: shares |> Enum.map(&elem(&1, 0)) |> Enum.sum() |> round(),
         carried_tokens: shares |> Enum.map(&elem(&1, 1)) |> Enum.sum() |> round()
       }}
    end)
  end

  # How many calls each code-mode program made, to split its one result.
  defp siblings(calls) do
    case calls |> Enum.map(& &1.parent_id) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        %{}

      parents ->
        from(t in LogicalToolCall,
          where: t.parent_id in ^parents,
          group_by: t.parent_id,
          select: {t.parent_id, count(t.id)}
        )
        |> Repo.all()
        |> Map.new()
    end
  end

  # A result block's tokens the first time a request carried it, and in all.
  defp block_tokens([]), do: %{}

  defp block_tokens(calls) do
    hashes = calls |> Enum.map(& &1.hash) |> Enum.uniq()

    from(a in TokenAttribution,
      join: r in RequestRecord,
      on: r.id == a.gateway_request_id,
      where: a.block_hash in ^hashes and is_nil(a.superseded_by),
      group_by: a.block_hash,
      select:
        {a.block_hash,
         %{
           first: fragment("(array_agg(? ORDER BY ?, ?))[1]", a.tokens, r.requested_at, a.id),
           carried: type(coalesce(sum(a.tokens), 0), :integer)
         }}
    )
    |> Repo.all()
    |> Map.new(fn {hash, row} -> {hash, %{row | first: row.first || 0}} end)
  end

  # Hosts the server's own tools were sent to (`NetworkTargets`'s
  # `mcp_server` executor). A program's block states targets for all its
  # calls, so each block counts once per tool.
  defp endpoints(filter, key) do
    filter
    |> placed()
    |> candidates()
    |> where([use_block: cb], not is_nil(cb.tool_network))
    |> select([call: t, session: s, use_block: cb], %{
      tool_name: t.tool_name,
      harness: s.harness,
      block_type: cb.block_type,
      hash: cb.hash,
      network: cb.tool_network
    })
    |> with_declared()
    |> select_declared()
    |> Repo.all()
    |> Enum.filter(&(row_key(&1) == key))
    |> Enum.map(&{&1.hash, ToolSource.classify(&1.tool_name, &1.harness, &1.block_type).tool, &1})
    |> Enum.uniq_by(fn {hash, tool, _row} -> {hash, tool} end)
    |> Enum.flat_map(fn {_hash, tool, row} ->
      for %{"executed_by" => "mcp_server", "via" => ^tool} = target <-
            Map.get(row.network, "targets", []),
          do: {target["host"], target["category"], target["confidence"], tool}
    end)
    |> Enum.frequencies()
    |> Enum.map(fn {{host, category, confidence, tool}, calls} ->
      %{host: host, category: category, confidence: confidence, tool: tool, calls: calls}
    end)
    |> Enum.sort_by(&{-&1.calls, &1.host || ""})
  end

  # The transport origin the harness reported for each call
  # (`ToolCallOutcome`, joined to the nested or direct call it matched).
  defp reported_connections(filter, key) do
    filter
    |> placed()
    |> candidates()
    |> join(:inner, [call: t], o in ToolCallOutcome,
      as: :outcome,
      on:
        (o.nested_tool_call_id == t.id or o.tool_call_id == t.id) and
          not is_nil(o.mcp_server_origin)
    )
    |> select([call: t, session: s, use_block: cb, request: r, outcome: o], %{
      tool_name: t.tool_name,
      harness: s.harness,
      block_type: cb.block_type,
      origin: o.mcp_server_origin,
      call_id: t.id,
      at: r.requested_at
    })
    |> with_declared()
    |> select_declared()
    |> Repo.all()
    |> Enum.filter(&(row_key(&1) == key))
    |> Enum.uniq_by(&{&1.call_id, &1.origin})
    |> Enum.group_by(& &1.origin)
    |> Enum.map(fn {origin, rows} ->
      connection(%{
        source: "client_reported",
        origin: origin,
        transport: if(origin == "stdio", do: "stdio", else: "url"),
        calls: rows |> Enum.uniq_by(& &1.call_id) |> length(),
        last_at: rows |> Enum.map(&to_datetime(&1.at)) |> latest()
      })
    end)
    |> Enum.sort_by(&{-&1.calls, &1.origin})
  end

  @connection %{
    source: nil,
    provider: nil,
    origin: nil,
    connector_id: nil,
    transport: nil,
    auth_mode: nil,
    scope: nil,
    calls: 0,
    requests: nil,
    last_at: nil
  }

  defp connection(fields) do
    row = Map.merge(@connection, fields)
    %{row | scope: scope(row)}
  end

  # Where an origin sits, computed at read time as the Network pages do, so
  # a later rule reclassifies history. Only an address has a scope.
  defp scope(%{source: "name_inferred"}), do: nil
  defp scope(%{transport: "tunnel"}), do: "private"
  defp scope(%{transport: "connector"}), do: "public"
  defp scope(%{transport: "stdio"}), do: "loopback"

  defp scope(%{origin: origin}) when is_binary(origin) do
    case Address.url(origin) do
      {:ok, %{host: host}} -> NetworkTargets.scope(host)
      _unparsed -> "unknown"
    end
  end

  defp scope(_connection), do: "unknown"

  defp to_datetime(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
  defp to_datetime(at), do: at

  defp people_rows(_rows, nil), do: []

  defp people_rows(rows, mapping) do
    rows
    |> Enum.group_by(&principal(&1, mapping))
    |> Enum.map(fn {id, person_rows} ->
      %{
        id: id,
        name: principal_name(mapping, id),
        calls: sum(person_rows, :calls),
        errors: sum(person_rows, :errors),
        sessions: person_rows |> Enum.map(& &1.session_id) |> Enum.uniq() |> length(),
        last_at: person_rows |> Enum.map(& &1.last_at) |> latest()
      }
    end)
    |> Enum.sort_by(&{-&1.calls, &1.name || ""})
  end

  defp session_rows(rows, mapping) do
    rows
    |> Enum.group_by(& &1.session_id)
    |> Enum.map(fn {id, [first | _] = call_rows} ->
      %{
        id: id,
        harness: first.harness,
        person: principal_name(mapping, principal(first, mapping)),
        calls: sum(call_rows, :calls),
        errors: sum(call_rows, :errors),
        tools:
          call_rows
          |> Enum.map(&ToolSource.classify(&1.tool_name, &1.harness, &1.block_type).tool)
          |> Enum.uniq()
          |> Enum.sort(),
        last_at: call_rows |> Enum.map(& &1.last_at) |> latest()
      }
    end)
    |> Enum.sort_by(& &1.last_at, {:desc, DateTime})
  end

  defp principal(_row, nil), do: nil

  defp principal(row, mapping) do
    case Org.resolve(identity(row), mapping) do
      {:principal, id} -> id
      :unattributed -> nil
    end
  end

  defp principal_name(_mapping, nil), do: nil

  defp principal_name(%{principals: principals}, id) do
    case Map.get(principals, id) do
      %{display_name: name} when is_binary(name) -> name
      _other -> nil
    end
  end

  @doc """
  Annotates tool-call rows (`Ixway.Observe.ToolCalls.for_session/1`) with
  their classification under `:source`, for a table that marks MCP calls.

  A code-mode program's calls (`:nested`) are classified too, under
  `:tool_source` (their `:source` already names where their outcome came
  from), and the carrying call gains `:program_servers`: the labels of the
  MCP servers its program called, in first-call order, `[]` when none.
  """
  @spec annotate([map()], harness :: String.t() | nil) :: [map()]
  def annotate(calls, harness) do
    Enum.map(calls, fn call ->
      nested =
        call
        |> Map.get(:nested, [])
        |> Enum.map(&Map.put(&1, :tool_source, ToolSource.classify(&1.tool_name || "", harness)))

      call
      |> Map.put(:source, ToolSource.classify(call.tool_name || "", harness))
      |> Map.put(:nested, nested)
      |> Map.put(:program_servers, program_servers(nested))
      |> Map.put(:operation, operation(nested))
    end)
  end

  @doc """
  The name a reader knows a call by: the tool itself for a wire call, and
  for a code-mode program the first call its program made, so a Codex
  session does not read as a column of `exec`. An MCP tool is named with its
  server (`ixway_demo · query`). The table and the replay both read this
  one label.
  """
  @spec operation_label(call :: map()) :: String.t()
  def operation_label(%{operation: %{label: label}}), do: label
  def operation_label(%{tool_name: name}) when is_binary(name), do: name
  def operation_label(_call), do: "unknown"

  # The program's first call, how many more it made, and their sources.
  # `nil` for a wire call with no program calls.
  defp operation([]), do: nil

  defp operation([first | rest]) do
    %{
      label: nested_label(first),
      source: first.tool_source,
      more: length(rest)
    }
  end

  defp nested_label(%{tool_source: %{kind: "mcp", tool: tool} = source}) do
    case source.label || source.server do
      nil -> tool
      server -> server <> " · " <> tool
    end
  end

  defp nested_label(%{tool_name: name}) when is_binary(name), do: name
  defp nested_label(_nested), do: "unknown"

  defp program_servers(nested) do
    for %{tool_source: %{kind: "mcp"} = source} <- nested,
        uniq: true,
        do: source.label || unnamed_label(source.origin)
  end

  # Calls joined to the request that carried their use half, with the
  # filter applied to that request. `:insights` is the request-entity
  # binding set with identity clauses (person, unit).
  defp placed(filter) do
    from(t in LogicalToolCall,
      as: :call,
      join: s in Session,
      as: :session,
      on: s.id == t.session_id,
      left_join: cb in ContentBlock,
      as: :use_block,
      on: cb.hash == t.use_block_hash,
      join: m in Message,
      on: m.id == coalesce(t.use_message_id, t.result_message_id),
      join: r in RequestRecord,
      as: :request,
      on: r.id == type(m.first_request_id, :binary_id),
      left_join: k in Key,
      as: :key,
      on: k.id == r.virtual_key_id,
      where: not is_nil(t.tool_name) and not t.has_nested
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:insights))
  end

  @typedoc """
  Every call in scope by harness, tool name and use-block type: the rows the
  report's built-in/MCP split folds. `pending` counts calls with no result
  yet (`is_error` NULL), which are neither errors nor successes. `server` is
  the `:key` of the server row an MCP call is counted under (a
  provider-reached call's own key, not its label), nil for any other call.
  """
  @type tool_total :: %{
          harness: String.t() | nil,
          tool_name: String.t(),
          block_type: String.t() | nil,
          server: String.t() | nil,
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          pending: non_neg_integer(),
          first_at: DateTime.t() | nil,
          last_at: DateTime.t() | nil
        }

  @doc """
  The per-tool rows `report/2`'s split is folded from, under the same
  placement and filter, for a reader that classifies them itself
  (`Ixway.Observe.AIBOM`) and must agree with this page's totals.
  """
  @spec tool_totals(Filter.t()) :: [tool_total()]
  def tool_totals(%Filter{} = filter) do
    filter
    |> placed()
    |> with_declared()
    |> totals_query()
    |> group_by([declared: d], [d.origin, d.connector_id, d.transport, d.label])
    |> select_declared()
    |> Repo.all()
    |> Enum.map(fn row ->
      row
      |> Map.put(:server, row_key(row))
      |> Map.drop([
        :declared_origin,
        :declared_connector_id,
        :declared_transport,
        :declared_label
      ])
    end)
  end

  @typedoc "How the harness reported reaching one server: `\"stdio\"` or a URL origin."
  @type server_connection :: %{
          key: String.t(),
          origin: String.t(),
          calls: non_neg_integer()
        }

  @doc """
  Every server's reported connections under the filter in one read: the
  read `server/3` makes for one key, grouped by each row's `:key` instead.
  Origins are what `Ixway.Execution.OTLPLogs` kept: `"stdio"` or a URL's
  scheme, host and port, never a path, query or user info.
  """
  @spec connections(Filter.t()) :: [server_connection()]
  def connections(%Filter{} = filter) do
    filter
    |> placed()
    |> candidates()
    |> join(:inner, [call: t], o in ToolCallOutcome,
      as: :outcome,
      on:
        (o.nested_tool_call_id == t.id or o.tool_call_id == t.id) and
          not is_nil(o.mcp_server_origin)
    )
    |> with_declared()
    |> group_by([call: t, session: s, use_block: cb, outcome: o, declared: d], [
      t.tool_name,
      s.harness,
      cb.block_type,
      o.mcp_server_origin,
      d.origin,
      d.connector_id,
      d.transport,
      d.label
    ])
    |> select([call: t, session: s, use_block: cb, outcome: o], %{
      tool_name: t.tool_name,
      harness: s.harness,
      block_type: cb.block_type,
      origin: o.mcp_server_origin,
      calls: fragment("count(DISTINCT ?)", t.id)
    })
    |> select_declared()
    |> Repo.all()
    |> Enum.flat_map(fn row ->
      case row_key(row) do
        nil -> []
        key -> [{{key, row.origin}, row.calls}]
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {{key, origin}, calls} ->
      %{key: key, origin: origin, calls: Enum.sum(calls)}
    end)
    |> Enum.sort_by(&{&1.key, -&1.calls, &1.origin})
  end

  # The declaration a provider-executed call's server was declared by, on the
  # request that carried the call: same provider, same label. At most one
  # row, so a call is never counted twice; nil for any other call.
  defp with_declared(query) do
    from([call: _t, use_block: _cb, request: _r] in query,
      left_lateral_join: d in subquery(declared_match()),
      as: :declared,
      on: true
    )
  end

  defp declared_match do
    from(d in RequestMCPServer,
      where:
        d.gateway_request_id == parent_as(:request).id and
          d.provider ==
            fragment(
              "CASE ? WHEN 'mcp_tool_use' THEN 'anthropic' WHEN 'mcp_call' THEN 'openai' END",
              parent_as(:use_block).block_type
            ) and
          fragment("starts_with(?, 'mcp__' || ? || '__')", parent_as(:call).tool_name, d.label),
      order_by: d.ordinal,
      limit: 1,
      select: %{
        origin: d.origin,
        connector_id: d.connector_id,
        transport: d.transport,
        label: d.label
      }
    )
  end

  defp select_declared(query) do
    select_merge(query, [declared: d], %{
      declared_origin: d.origin,
      declared_connector_id: d.connector_id,
      declared_transport: d.transport,
      declared_label: d.label
    })
  end

  # The servers declared to a provider by requests in scope, placed and
  # filtered through the declaring request exactly as calls are.
  defp declarations(filter) do
    from(d in RequestMCPServer,
      join: r in RequestRecord,
      as: :request,
      on: r.id == d.gateway_request_id,
      left_join: k in Key,
      as: :key,
      on: k.id == r.virtual_key_id
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:insights))
    |> group_by([d], [d.provider, d.label, d.origin, d.connector_id, d.transport, d.auth_mode])
    |> select([d, request: r], %{
      provider: d.provider,
      label: d.label,
      origin: d.origin,
      connector_id: d.connector_id,
      transport: d.transport,
      auth_mode: d.auth_mode,
      requests: count(d.gateway_request_id, :distinct),
      last_at: type(max(r.requested_at), :utc_datetime_usec)
    })
    |> Repo.all()
  end

  defp totals_query(query) do
    from([call: t, session: s, use_block: cb, request: r] in query,
      group_by: [s.harness, t.tool_name, cb.block_type],
      select: %{
        harness: s.harness,
        tool_name: t.tool_name,
        block_type: cb.block_type,
        calls: count(t.id),
        errors: fragment("count(*) FILTER (WHERE ? = true)", t.is_error),
        pending: fragment("count(*) FILTER (WHERE ? IS NULL)", t.is_error),
        first_at: type(min(r.requested_at), :utc_datetime_usec),
        last_at: type(max(r.requested_at), :utc_datetime_usec)
      }
    )
  end

  defp per_session_query(query) do
    from(
      [call: t, session: s, use_block: cb, request: r, declared: d] in with_declared(
        candidates(query)
      ),
      group_by: [
        t.session_id,
        s.harness,
        t.tool_name,
        cb.block_type,
        r.project_id,
        r.virtual_key_id,
        r.account_uuid,
        r.asserted_user,
        r.application_name,
        d.origin,
        d.connector_id,
        d.transport,
        d.label
      ],
      select: %{
        session_id: type(t.session_id, Ecto.UUID),
        harness: s.harness,
        tool_name: t.tool_name,
        block_type: cb.block_type,
        project_id: type(r.project_id, Ecto.UUID),
        key_id: type(r.virtual_key_id, Ecto.UUID),
        account_uuid: r.account_uuid,
        asserted_user: r.asserted_user,
        application: r.application_name,
        calls: count(t.id),
        errors: fragment("count(*) FILTER (WHERE ? = true)", t.is_error),
        first_at: type(min(r.requested_at), :utc_datetime_usec),
        last_at: type(max(r.requested_at), :utc_datetime_usec),
        declared_origin: d.origin,
        declared_connector_id: d.connector_id,
        declared_transport: d.transport,
        declared_label: d.label
      }
    )
  end

  # `tool_defs` children of the composition: name and token cost.
  defp definitions(filter) do
    [filter: filter]
    |> Composition.breakdown()
    |> Map.fetch!(:buckets)
    |> Enum.find_value([], fn
      %{key: "tool_defs", children: children} -> children
      _other -> nil
    end)
  end

  # Rows that classify as MCP, folded per server identity, with the servers
  # declared to a provider beside them. `mapping` is nil for a session read,
  # which counts no people.
  defp servers(rows, definitions, declared, mapping) do
    called =
      for row <- rows,
          source = classify(row),
          ToolSource.mcp?(source),
          do: {row_identity(source, row), source, row}

    offered =
      for definition <- definitions,
          source = ToolSource.classify(definition.name),
          ToolSource.mcp?(source),
          do: {{:named, server_key(source)}, source, definition}

    declared = for row <- declared, do: {declared_identity(row), nil, row}

    by_key = fn entries -> Enum.group_by(entries, &key_of(elem(&1, 0))) end
    called_by = by_key.(called)
    offered_by = by_key.(offered)
    declared_by = by_key.(declared)

    [called_by, offered_by, declared_by]
    |> Enum.flat_map(&Map.keys/1)
    |> Enum.uniq()
    |> Enum.map(fn key ->
      entries = Map.get(called_by, key, []) ++ Map.get(offered_by, key, [])
      declarations = Map.get(declared_by, key, [])
      [{identity, _source, _row} | _] = entries ++ declarations

      server_row(
        key,
        identity,
        Map.get(called_by, key, []),
        Map.get(offered_by, key, []),
        declarations,
        mapping
      )
    end)
    |> Enum.sort_by(
      &{-&1.calls, -&1.definition_tokens, -&1.declared_requests, String.downcase(&1.label)}
    )
  end

  @doc """
  The name-only key a server's row and page go by: its name, or
  `unnamed:<origin>` for a call that names none. Only meaningful for an MCP
  classification. A provider-reached server's row has its own key (see the
  moduledoc); a link built from a name alone lands on the client-side row.
  """
  @spec server_key(source :: ToolSource.t()) :: String.t()
  def server_key(%{server: nil, origin: origin}), do: "unnamed:" <> origin
  def server_key(%{server: server}), do: server

  defp server_row(key, identity, called, offered, declared, mapping) do
    rows = Enum.map(called, &elem(&1, 2))
    definitions = Enum.map(offered, &elem(&1, 2))
    declarations = Enum.map(declared, &elem(&1, 2))
    sources = Enum.map(called ++ offered, &elem(&1, 1))

    tools =
      (Enum.map(called, fn {_identity, s, row} -> {s.tool, {:call, row}} end) ++
         Enum.map(offered, fn {_identity, s, definition} ->
           {s.tool, {:definition, definition}}
         end))
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {tool, entries} -> tool_row(tool, entries) end)
      |> Enum.sort_by(&{-&1.calls, -&1.definition_tokens, &1.tool})

    base = base(identity, sources, rows, declarations)

    Map.merge(base, %{
      key: key,
      reach: reach(identity),
      provider: identity_provider(identity),
      declared_requests: sum(declarations, :requests),
      last_declared_at: declarations |> Enum.map(& &1.last_at) |> latest(),
      connections: connections(identity, base, rows, declarations),
      harnesses:
        rows |> Enum.map(& &1.harness) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort(),
      calls: sum(rows, :calls),
      errors: sum(rows, :errors),
      sessions: rows |> Enum.map(& &1.session_id) |> Enum.uniq() |> length(),
      people: people(rows, mapping),
      definition_tokens: definitions |> Enum.map(& &1.tokens) |> Enum.sum(),
      definitions: definitions_mode(definitions, rows),
      tools_offered: Enum.count(tools, & &1.offered?),
      tools_called: Enum.count(tools, &(&1.calls > 0)),
      names:
        (Enum.map(rows, & &1.tool_name) ++ Enum.map(definitions, & &1.name))
        |> Enum.uniq()
        |> Enum.sort(),
      first_at: rows |> Enum.map(&Map.get(&1, :first_at)) |> earliest(),
      last_at: rows |> Enum.map(& &1.last_at) |> latest(),
      tools: tools
    })
  end

  # A client-side server reads as its names say; a provider-reached one is
  # the provider's, labelled as it was declared (or as the call spelled it).
  defp base({:named, _key}, [source | _] = sources, _rows, _declarations) do
    %{
      server: source.server,
      label: source.label || unnamed_label(source.origin),
      origin: origin(sources, source),
      transport: transport(sources, source),
      naming: source.naming
    }
  end

  defp base(identity, sources, rows, declarations) do
    label =
      Enum.find_value(declarations, & &1.label) ||
        Enum.find_value(rows, &Map.get(&1, :declared_label)) ||
        Enum.find_value(sources, & &1.server) ||
        connector_label(identity)

    %{
      server: label,
      label: label,
      origin: "provider",
      transport: "remote",
      naming: Enum.find_value(sources, & &1.naming) || "declared"
    }
  end

  defp connector_label({:connector, _provider, id}), do: id
  defp connector_label(_identity), do: "Declared MCP server"

  # The ways this row's server is reached that the report can state cheaply:
  # each declaration's origin (with the provider calls that matched it), and
  # for a row nothing declared, what its names infer. Telemetry-reported
  # transports join in `server/3`.
  defp connections({:named, _key}, base, rows, _declarations) do
    [
      connection(%{
        source: "name_inferred",
        transport: base.transport,
        calls: sum(rows, :calls),
        last_at: rows |> Enum.map(& &1.last_at) |> latest()
      })
    ]
  end

  defp connections(identity, base, rows, declarations) do
    calls_by_declaration =
      Enum.group_by(
        rows,
        &{&1.declared_origin, &1.declared_connector_id, &1.declared_transport}
      )

    declared =
      declarations
      |> Enum.group_by(&{&1.origin, &1.connector_id, &1.transport, &1.auth_mode})
      |> Enum.map(fn {{origin, connector_id, transport, auth_mode}, group} ->
        matched = Map.get(calls_by_declaration, {origin, connector_id, transport}, [])

        connection(%{
          source: "provider_declared",
          provider: identity_provider(identity),
          origin: origin,
          connector_id: connector_id,
          transport: transport,
          auth_mode: auth_mode,
          calls: sum(matched, :calls),
          requests: sum(group, :requests),
          last_at: group |> Enum.map(& &1.last_at) |> latest()
        })
      end)
      |> Enum.sort_by(&{-&1.calls, -&1.requests, &1.origin || ""})

    # Provider calls with no declaration in scope (history before
    # declarations were kept): reached by the provider, origin unstated.
    undeclared = Map.get(calls_by_declaration, {nil, nil, nil}, [])

    if undeclared == [] and declared != [] do
      declared
    else
      declared ++
        [
          connection(%{
            source: "name_inferred",
            provider: identity_provider(identity),
            transport: base.transport,
            calls: sum(undeclared, :calls),
            last_at: undeclared |> Enum.map(& &1.last_at) |> latest()
          })
        ]
    end
  end

  defp definitions_mode([_ | _], _rows), do: "sent"
  defp definitions_mode([], [_ | _]), do: "on_demand"
  defp definitions_mode([], []), do: "none"

  defp latest(times), do: times |> Enum.reject(&is_nil/1) |> Enum.max(DateTime, fn -> nil end)
  defp earliest(times), do: times |> Enum.reject(&is_nil/1) |> Enum.min(DateTime, fn -> nil end)

  # Provider execution anywhere in a server's calls is the stronger fact.
  # Since a named provider call has its own row, that is now only the
  # unnamed provider row; kept so a classification change cannot regress it.
  defp origin(sources, source) do
    if Enum.any?(sources, &(&1.origin == "provider")),
      do: "provider",
      else: source.origin
  end

  defp transport(sources, source) do
    if Enum.any?(sources, &(&1.transport == "remote")),
      do: "remote",
      else: source.transport
  end

  defp unnamed_label("provider"), do: "Provider-hosted (server not named)"
  defp unnamed_label(_origin), do: "Server named in call arguments"

  defp tool_row(tool, entries) do
    calls = for {:call, row} <- entries, do: row
    definitions = for {:definition, definition} <- entries, do: definition

    %{
      tool: tool,
      name:
        Enum.find_value(calls, fn row -> row.tool_name end) ||
          Enum.find_value(definitions, & &1.name),
      calls: sum(calls, :calls),
      errors: sum(calls, :errors),
      sessions: calls |> Enum.map(& &1.session_id) |> Enum.uniq() |> length(),
      definition_tokens: definitions |> Enum.map(& &1.tokens) |> Enum.sum(),
      offered?: definitions != [],
      last_at: calls |> Enum.map(& &1.last_at) |> latest()
    }
  end

  defp people(_rows, nil), do: 0

  defp people(rows, mapping) do
    rows
    |> Enum.flat_map(fn row ->
      case Org.resolve(identity(row), mapping) do
        {:principal, id} -> [id]
        :unattributed -> []
      end
    end)
    |> Enum.uniq()
    |> length()
  end

  defp identity(row) do
    Spend.identity_value(
      row.project_id,
      row.key_id || "",
      row.account_uuid,
      row.asserted_user,
      row.application
    )
  end

  defp split(rows) do
    rows
    |> Enum.group_by(&ToolSource.classify(&1.tool_name, &1.harness, &1.block_type).kind)
    |> Enum.map(fn {kind, kind_rows} ->
      %{
        kind: kind,
        calls: sum(kind_rows, :calls),
        errors: sum(kind_rows, :errors),
        by_harness:
          kind_rows
          |> Enum.group_by(&(&1.harness || "other"))
          |> Map.new(fn {harness, harness_rows} -> {harness, sum(harness_rows, :calls)} end)
      }
    end)
    |> Enum.sort_by(&Enum.find_index(ToolSource.kinds(), fn kind -> kind == &1.kind end))
  end

  defp totals(servers, split, session_rows, definitions, mapping) do
    mcp_rows =
      Enum.filter(session_rows, fn row ->
        ToolSource.mcp?(ToolSource.classify(row.tool_name, row.harness, row.block_type))
      end)

    %{
      servers: length(servers),
      mcp_calls: sum(servers, :calls),
      mcp_errors: sum(servers, :errors),
      tool_calls: sum(split, :calls),
      sessions: mcp_rows |> Enum.map(& &1.session_id) |> Enum.uniq() |> length(),
      people: people(mcp_rows, mapping),
      definition_tokens:
        definitions
        |> Enum.filter(&ToolSource.mcp?(ToolSource.classify(&1.name)))
        |> Enum.map(& &1.tokens)
        |> Enum.sum(),
      remote: Enum.count(servers, &(&1.transport == "remote")),
      unknown_transport: Enum.count(servers, &(&1.transport == "unknown")),
      declared: Enum.count(servers, &(&1.declared_requests > 0))
    }
  end

  defp sum(rows, field), do: rows |> Enum.map(&(Map.get(&1, field) || 0)) |> Enum.sum()
end
