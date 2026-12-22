defmodule Ixway.Observe.AIBOM.Reads do
  @moduledoc """
  The ledger reads behind `Ixway.Observe.AIBOM` that no existing report
  already makes: requests by dispatched model, by harness and by asserted
  application, what providers reported serving each model, typed
  subagents, system-prompt fingerprints, and the latest local deployment
  observation of each model.

  Every read starts from `gateway_requests` (`as: :request`, with the key
  as `:key`) and composes the caller's filter over the same
  `Ixway.Query.Bindings` set (`:insights`) the Agents reports use, so a
  clause narrows each read exactly as it narrows theirs. Calls are placed by
  the request that first carried their use half, as `Ixway.Observe.SkillUsage`
  places them. Each read groups to a handful of rows per model, harness,
  application or name: nothing here returns one row per request.

  Timings follow `Ixway.Observe.Performance`: a request missing a timestamp
  has no value for that timing, `percentile_cont` ignores it, and a group
  with none is `nil`, never zero. Unlike that page the bill does not cap its
  window: the timing read groups exactly the rows the model read already
  scans.

  Money follows the ledger: `cost_usd` is summed only over priced rows, so a
  group with none is `nil`, never `0`; unpriced rows are counted apart.
  Token sums skip a row with no recorded usage, so a group with none is `nil`.
  """

  import Ecto.Query

  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Key, Refusal}
  alias Ixway.LocalInference.Deployment

  alias Ixway.Observe.{
    Agent,
    Blocks,
    ContentBlock,
    Message,
    RequestRecord,
    Session,
    SkillText,
    TokenAttribution,
    ToolCall
  }

  alias Ixway.Observe.Extract.Eligibility

  # Milliseconds between two timestamps, as a percentile over the group, to
  # a tenth: `percentile_cont` ignores the NULL a missing timestamp gives.
  @percentile """
  round((percentile_cont(?) WITHIN GROUP (ORDER BY extract(epoch from (? - ?)) * 1000))::numeric, 1)::float8
  """

  @targets """
  SELECT * FROM jsonb_to_recordset(?->'targets') AS n(category text, host text)
  """

  # `Ixway.Observe.Accretion`'s provider-executed use types.
  @provider_use_types ~w(server_tool_use web_search_call mcp_tool_use mcp_call)
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @typedoc "Sums every request-grain read carries."
  @type usage :: %{
          requests: non_neg_integer(),
          errors: non_neg_integer(),
          first_at: DateTime.t() | nil,
          last_at: DateTime.t() | nil,
          input_tokens: non_neg_integer() | nil,
          output_tokens: non_neg_integer() | nil,
          cost_usd: Decimal.t() | nil,
          unpriced: non_neg_integer()
        }

  @doc """
  The filter's requests: all of them, and those never dispatched to a
  backend (refused, failed before routing), which no model can claim.
  """
  @spec totals(Filter.t()) :: %{
          requests: non_neg_integer(),
          undispatched: non_neg_integer(),
          first_at: DateTime.t() | nil,
          last_at: DateTime.t() | nil
        }
  def totals(%Filter{} = filter) do
    filter
    |> requests()
    |> select([request: r], %{
      requests: count(r.id),
      undispatched: filter(count(r.id), is_nil(r.backend_id) or is_nil(r.resolved_model)),
      first_at: type(min(r.requested_at), :utc_datetime_usec),
      last_at: type(max(r.requested_at), :utc_datetime_usec)
    })
    |> Repo.one()
  end

  @doc """
  The gateway controls set on the keys that carried the filter's requests,
  in one aggregate: how many keys, and how many of them have raw capture off
  (their own setting, or privacy mode), are private (their own flag or their
  project's, ADR-0280), carry a budget, a requests-per-minute or a
  tokens-per-minute limit, an allowed-intent list, or sit in a project with
  an allowed-model list. Counts only: no key is named.
  """
  @spec key_controls(Filter.t()) :: %{
          keys: non_neg_integer(),
          capture_off: non_neg_integer(),
          private: non_neg_integer(),
          budget: non_neg_integer(),
          rpm: non_neg_integer(),
          tpm: non_neg_integer(),
          allowed_intents: non_neg_integer(),
          allowed_models: non_neg_integer()
        }
  def key_controls(%Filter{} = filter) do
    carried =
      filter
      |> requests()
      |> where([request: r], not is_nil(r.virtual_key_id))
      |> select([request: r], r.virtual_key_id)

    from(k in Key,
      left_join: p in Project,
      on: p.id == k.project_id,
      where: k.id in subquery(carried),
      select: %{
        keys: count(k.id),
        capture_off:
          filter(
            count(k.id),
            not k.raw_capture or k.privacy_mode or coalesce(p.privacy_mode, false)
          ),
        private: filter(count(k.id), k.privacy_mode or coalesce(p.privacy_mode, false)),
        budget: filter(count(k.id), not is_nil(k.budget_usd)),
        rpm: filter(count(k.id), not is_nil(k.rpm_limit)),
        tpm: filter(count(k.id), not is_nil(k.tpm_limit)),
        allowed_intents: filter(count(k.id), not is_nil(k.allowed_intents)),
        allowed_models: filter(count(k.id), not is_nil(p.allowed_models))
      }
    )
    |> Repo.one()
  end

  @doc """
  One row per dispatched `(resolved_model, backend_id)`: its usage, the
  distinct `requested_model` strings that resolved to it, the credential
  modes it was reached with and its distinct sessions.
  """
  @spec models(Filter.t()) :: [map()]
  def models(%Filter{} = filter) do
    filter
    |> requests()
    |> where([request: r], not is_nil(r.resolved_model) and not is_nil(r.backend_id))
    |> group_by([request: r], [r.resolved_model, r.backend_id])
    |> select([request: r], %{
      model: r.resolved_model,
      backend: r.backend_id,
      requested: fragment("array_remove(array_agg(DISTINCT ?), NULL)", r.requested_model),
      auth_modes: fragment("array_remove(array_agg(DISTINCT ?), NULL)", r.auth_mode),
      sessions: count(r.derived_session_id, :distinct)
    })
    |> select_merge(^usage_fields())
    |> order_by([request: r], [r.backend_id, r.resolved_model])
    |> Repo.all()
  end

  @doc """
  What providers reported serving each dispatched `(resolved_model,
  backend_id)` (ADR-0295): one row per `served_source` and `served_model`
  with its request count. A NULL source is a row recorded before the
  ledger kept the provider's answer.
  """
  @spec served(Filter.t()) :: [map()]
  def served(%Filter{} = filter) do
    filter
    |> requests()
    |> where([request: r], not is_nil(r.resolved_model) and not is_nil(r.backend_id))
    |> group_by([request: r], [r.resolved_model, r.backend_id, r.served_source, r.served_model])
    |> select([request: r], %{
      model: r.resolved_model,
      backend: r.backend_id,
      source: r.served_source,
      served_model: r.served_model,
      requests: count(r.id)
    })
    |> Repo.all()
  end

  @doc """
  One row per harness, harness source and dispatched model (either side of
  which may be nil): usage, and the client versions sessions recorded.
  Requests that derived no session have no harness and are not here.
  """
  @spec harness_models(Filter.t()) :: [map()]
  def harness_models(%Filter{} = filter) do
    filter
    |> requests()
    |> join(:inner, [request: r], s in Session, as: :session, on: s.id == r.derived_session_id)
    |> group_by([request: r, session: s], [
      s.harness,
      s.harness_source,
      r.resolved_model,
      r.backend_id
    ])
    |> select([request: r, session: s], %{
      harness: s.harness,
      source: s.harness_source,
      model: r.resolved_model,
      backend: r.backend_id,
      client_versions: fragment("array_remove(array_agg(DISTINCT ?), NULL)", s.client_version)
    })
    |> select_merge(^usage_fields())
    |> Repo.all()
  end

  @doc """
  Distinct sessions per harness and harness source. A session has one of
  each, so a harness's sessions are the sum of its sources'.
  """
  @spec harness_sessions(Filter.t()) :: [map()]
  def harness_sessions(%Filter{} = filter) do
    filter
    |> requests()
    |> join(:inner, [request: r], s in Session, as: :session, on: s.id == r.derived_session_id)
    |> group_by([session: s], [s.harness, s.harness_source])
    |> select([session: s], %{
      harness: s.harness,
      source: s.harness_source,
      sessions: count(s.id, :distinct)
    })
    |> Repo.all()
  end

  @doc """
  One row per asserted application, environment, release and dispatched
  model, for requests that asserted an application (`x-ixway-application`).
  """
  @spec application_models(Filter.t()) :: [map()]
  def application_models(%Filter{} = filter) do
    filter
    |> requests()
    |> where([request: r], not is_nil(r.application_name))
    |> group_by([request: r], [
      r.application_name,
      r.environment,
      r.release,
      r.resolved_model,
      r.backend_id
    ])
    |> select([request: r], %{
      application: r.application_name,
      environment: r.environment,
      release: r.release,
      model: r.resolved_model,
      backend: r.backend_id
    })
    |> select_merge(^usage_fields())
    |> Repo.all()
  end

  @doc """
  Typed subagents (`tool_calls.invoked_kind = 'agent_type'`): the spawn
  calls naming each type, how many agents those calls spawned (through the
  spawn edge, as `Ixway.Observe.SessionInvocations` counts them), their
  sessions and the harnesses they ran in.
  """
  @spec agent_types(Filter.t()) :: [map()]
  def agent_types(%Filter{} = filter) do
    from(t in ToolCall,
      as: :call,
      join: s in Session,
      as: :session,
      on: s.id == t.session_id,
      join: m in Message,
      on: m.id == coalesce(t.use_message_id, t.result_message_id),
      join: r in RequestRecord,
      as: :request,
      on: r.id == type(m.first_request_id, :binary_id),
      left_join: k in Key,
      as: :key,
      on: k.id == r.virtual_key_id,
      left_join: a in Agent,
      on: a.session_id == t.session_id and a.spawning_tool_use_id == t.tool_use_id,
      where: t.invoked_kind == "agent_type" and not is_nil(t.invoked_name),
      group_by: t.invoked_name,
      select: %{
        name: t.invoked_name,
        calls: count(t.id, :distinct),
        errors: fragment("count(DISTINCT ?) FILTER (WHERE ? = true)", t.id, t.is_error),
        pending: fragment("count(DISTINCT ?) FILTER (WHERE ? IS NULL)", t.id, t.is_error),
        subagents: count(a.id, :distinct),
        sessions: count(t.session_id, :distinct),
        harnesses: fragment("array_remove(array_agg(DISTINCT ?), NULL)", s.harness),
        first_at: type(min(r.requested_at), :utc_datetime_usec),
        last_at: type(max(r.requested_at), :utc_datetime_usec)
      }
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:insights))
    |> Repo.all()
  end

  @doc """
  Distinct system-prompt fingerprints (`gateway_requests.system_fingerprint`,
  `Ixway.Observe.Blocks.fingerprint/2` over the system section's block
  hashes). A request with no system section carries the empty section's
  fingerprint, which names no prompt and is not counted.

  `:count` returns only how many there are. `:rows` returns each one with
  its requests and window, and whether any of its traffic is on a key or
  project that is currently private (ADR-0280).
  """
  @spec system_prompts(Filter.t(), :count | :rows) :: non_neg_integer() | [map()]
  def system_prompts(%Filter{} = filter, :count) do
    filter
    |> fingerprinted()
    |> select([fingerprint: f], count(f.system_fingerprint, :distinct))
    |> Repo.one()
  end

  def system_prompts(%Filter{} = filter, :rows) do
    private =
      filter
      |> fingerprinted()
      |> where([request: r], r.virtual_key_id in subquery(Eligibility.private_key_ids()))
      |> distinct(true)
      |> select([fingerprint: f], f.system_fingerprint)
      |> Repo.all()
      |> MapSet.new()

    filter
    |> fingerprinted()
    |> group_by([fingerprint: f], f.system_fingerprint)
    |> select([request: r, fingerprint: f], %{
      fingerprint: f.system_fingerprint,
      requests: count(r.id),
      first_at: type(min(r.requested_at), :utc_datetime_usec),
      last_at: type(max(r.requested_at), :utc_datetime_usec)
    })
    |> order_by([fingerprint: f], f.system_fingerprint)
    |> Repo.all()
    |> Enum.map(&Map.put(&1, :private?, MapSet.member?(private, &1.fingerprint)))
  end

  @doc """
  The tool definitions the filter's requests carried, by definition hash
  (ADR-0298). A request's `tools_fingerprint` is
  `Ixway.Observe.Blocks.fingerprint/2` over its tools section's block
  hashes, so one aggregate groups the requests by fingerprint (the empty
  section's excluded, as `system_prompts/2` excludes it), with up to three
  candidate requests each, latest first. One batched read of each
  candidate's tools section through the logical input view
  (`request_input_blocks`, so a suffix row inherits its base's blocks even
  when the base lies before the window) gives the definitions' block hashes
  and tool names; a candidate is accepted only when those hashes recompute
  its fingerprint, and otherwise the next candidate is read.

  At most `cap` fingerprints are read, the most-used first. Returns
  `%{definitions: [%{fingerprint, requests, tools: [{name, hash}]}],
  fingerprints: total, unread: count}`, `unread` counting fingerprints over
  the cap or with no candidate that recomputed.
  """
  @spec tool_definitions(Filter.t(), cap :: pos_integer()) :: %{
          definitions: [map()],
          fingerprints: non_neg_integer(),
          unread: non_neg_integer()
        }
  def tool_definitions(%Filter{} = filter, cap) do
    empty = Blocks.fingerprint([], :tools)

    base =
      filter
      |> requests()
      |> join(:inner, [request: r], f in "gateway_requests", as: :tools, on: f.id == r.id)
      |> where([tools: f], not is_nil(f.tools_fingerprint) and f.tools_fingerprint != ^empty)

    total = base |> select([tools: f], count(f.tools_fingerprint, :distinct)) |> Repo.one()

    groups =
      base
      |> group_by([tools: f], f.tools_fingerprint)
      |> select([request: r, tools: f], %{
        fingerprint: f.tools_fingerprint,
        requests: count(r.id),
        candidates:
          type(
            fragment("(array_agg(? ORDER BY ? DESC, ? DESC))[1:3]", r.id, r.requested_at, r.id),
            {:array, :binary_id}
          )
      })
      |> order_by([request: r, tools: f], desc: count(r.id), asc: f.tools_fingerprint)
      |> limit(^cap)
      |> Repo.all()

    definitions = represent(groups, 0, [])
    %{definitions: definitions, fingerprints: total, unread: total - length(definitions)}
  end

  # Reads each group's candidate at `round`; a group whose candidate's
  # blocks recompute its fingerprint is resolved, the rest try the next.
  defp represent([], _round, resolved), do: resolved

  defp represent(groups, round, resolved) do
    # A group with no candidate left is unread.
    current = Enum.filter(groups, &(length(&1.candidates) > round))
    blocks = current |> Enum.map(&Enum.at(&1.candidates, round)) |> tools_sections()

    {done, pending} =
      Enum.reduce(current, {resolved, []}, fn group, {done, pending} ->
        tools = Map.get(blocks, Enum.at(group.candidates, round), [])
        hashes = Enum.map(tools, & &1.hash)

        if tools != [] and Blocks.fingerprint_hashes(hashes) == group.fingerprint do
          entry = %{
            fingerprint: group.fingerprint,
            requests: group.requests,
            tools: Enum.map(tools, &{&1.tool_name, &1.hash})
          }

          {[entry | done], pending}
        else
          {done, [group | pending]}
        end
      end)

    represent(pending, round + 1, done)
  end

  defp tools_sections([]), do: %{}

  defp tools_sections(ids) do
    from(v in "request_input_blocks",
      join: c in ContentBlock,
      on: c.hash == v.block_hash,
      where: v.gateway_request_id in type(^ids, {:array, :binary_id}) and v.section == "tools",
      order_by: [v.gateway_request_id, v.position],
      select: %{
        request_id: type(v.gateway_request_id, :binary_id),
        hash: v.block_hash,
        tool_name: c.tool_name
      }
    )
    |> Repo.all()
    |> Enum.group_by(& &1.request_id, &Map.delete(&1, :request_id))
  end

  @doc """
  The skill bodies the filter's traffic carried (ADR-0298): user text blocks
  marked `skill_body`, each placed by the request that first carried its
  message (`messages.first_request_id`), as the agent-type read places its
  rows, and named as `Ixway.Observe.SkillText` names them, so a plugin
  skill's body keeps its namespace. One row per skill name and stored body: its activations (the
  messages that carried it) and its canonical content, or `nil` when the
  text was never stored or has been forgotten. The block's own hash is read
  only to tell bodies apart and never leaves this module's callers' parts.
  """
  @spec skill_bodies(Filter.t()) :: [map()]
  def skill_bodies(%Filter{} = filter) do
    name =
      dynamic([block: c], fragment("coalesce(?, ?)", ^SkillText.message_name(), c.invoked_name))

    from(mb in "message_blocks",
      join: m in Message,
      as: :message,
      on: m.id == mb.message_id,
      join: c in ContentBlock,
      as: :block,
      on: c.hash == mb.block_hash,
      join: r in RequestRecord,
      as: :request,
      on: r.id == type(m.first_request_id, :binary_id),
      left_join: k in Key,
      as: :key,
      on: k.id == r.virtual_key_id,
      where: c.invoked_kind == "skill_body" and not is_nil(c.invoked_name)
    )
    |> group_by(^[name, dynamic([block: c], c.hash)])
    |> select(
      ^%{
        name: name,
        block: dynamic([block: c], c.hash),
        activations: dynamic([mb], count(mb.message_id, :distinct)),
        content:
          dynamic(
            [block: c],
            fragment(
              "CASE WHEN ? IS NULL AND NOT ? THEN ? END",
              c.content_forgotten_at,
              c.content_omitted,
              c.content
            )
          )
      }
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:insights))
    |> Repo.all()
  end

  # The fingerprint is a column the schema does not map; a schemaless join
  # on the primary key reads it without widening `RequestRecord`.
  defp fingerprinted(filter) do
    empty = Blocks.fingerprint([], :system)

    filter
    |> requests()
    |> join(:inner, [request: r], f in "gateway_requests", as: :fingerprint, on: f.id == r.id)
    |> where(
      [fingerprint: f],
      not is_nil(f.system_fingerprint) and f.system_fingerprint != ^empty
    )
  end

  @doc """
  The latest engine observation of each `{backend, model}` pair
  (`Ixway.LocalInference.Deployment`): its detected facts and when they
  were observed. Who reviewed it is not read.
  """
  @spec deployments([{backend :: String.t(), model :: String.t()}]) :: %{
          optional({String.t(), String.t()}) => map()
        }
  def deployments([]), do: %{}

  def deployments(pairs) do
    match =
      Enum.reduce(pairs, false, fn {backend, model}, acc ->
        dynamic([d], ^acc or (d.backend == ^backend and d.model == ^model))
      end)

    from(d in Deployment,
      where: ^match,
      distinct: [d.backend, d.model],
      order_by: [asc: d.backend, asc: d.model, desc: d.observed_at, desc: d.id],
      select: %{
        backend: d.backend,
        model: d.model,
        facts: d.facts,
        observed_at: d.observed_at,
        reviewed?: not is_nil(d.reviewed_at)
      }
    )
    |> Repo.all()
    |> Map.new(&{{&1.backend, &1.model}, &1})
  end

  @doc """
  Upstream timings and outcomes per dispatched `(resolved_model,
  backend_id)` and per backend, in one read (`GROUPING SETS`): the 50th and
  95th percentile of time to first byte (`first_byte_at -
  upstream_started_at`) and of total duration (`completed_at -
  upstream_started_at`) in milliseconds, how many requests carried each
  timing, and the requests by outcome as `Ixway.Observe.RequestOutcome`
  derives it (`ok`, `failed`, `refused`, `cancelled`). `model_level?` is
  false on a backend's own row. A percentile no request timed is `nil`.
  """
  @spec performance(Filter.t()) :: [map()]
  def performance(%Filter{} = filter) do
    dimensions = Refusal.dimensions()

    filter
    |> requests()
    |> where([request: r], not is_nil(r.resolved_model) and not is_nil(r.backend_id))
    |> group_by(
      [request: r],
      fragment("GROUPING SETS ((?, ?), (?))", r.backend_id, r.resolved_model, r.backend_id)
    )
    |> select([request: r], %{
      backend: r.backend_id,
      model: r.resolved_model,
      model_level?: fragment("GROUPING(?) = 0", r.resolved_model),
      first_byte_p50: fragment(@percentile, 0.5, r.first_byte_at, r.upstream_started_at),
      first_byte_p95: fragment(@percentile, 0.95, r.first_byte_at, r.upstream_started_at),
      first_byte_requests:
        filter(count(r.id), not is_nil(r.first_byte_at) and not is_nil(r.upstream_started_at)),
      duration_p50: fragment(@percentile, 0.5, r.completed_at, r.upstream_started_at),
      duration_p95: fragment(@percentile, 0.95, r.completed_at, r.upstream_started_at),
      duration_requests:
        filter(count(r.id), not is_nil(r.completed_at) and not is_nil(r.upstream_started_at)),
      ok: filter(count(r.id), r.status == "ok"),
      cancelled: filter(count(r.id), r.status == "client_cancelled"),
      refused:
        fragment(
          "count(*) FILTER (WHERE ? = 'gateway_error' AND coalesce((?->>'dimension') = ANY(?), false))",
          r.status,
          r.error,
          ^dimensions
        ),
      failed:
        fragment(
          "count(*) FILTER (WHERE ? = 'upstream_error' OR (? = 'gateway_error' AND NOT coalesce((?->>'dimension') = ANY(?), false)))",
          r.status,
          r.status,
          r.error,
          ^dimensions
        )
    })
    |> Repo.all()
  end

  @doc """
  Which tool reached which destination: one row per tool name, harness,
  use-block type, destination host (`nil` for a call that named only a
  category) and category, from the destinations each call's use block
  states (`content_blocks.tool_network`). Calls are placed and filtered by
  the request that first carried their use half, as
  `Ixway.Observe.NetworkUsage` places them.
  """
  @spec tool_destinations(Filter.t()) :: [map()]
  def tool_destinations(%Filter{} = filter) do
    filter
    |> placed_calls()
    |> join(:inner, [call: t], cb in ContentBlock,
      as: :use_block,
      on: cb.hash == t.use_block_hash and not is_nil(cb.tool_network)
    )
    |> join(:inner_lateral, [use_block: cb], n in fragment(@targets, cb.tool_network),
      as: :target,
      on: true
    )
    |> group_by([call: t, session: s, use_block: cb, target: n], [
      t.tool_name,
      s.harness,
      cb.block_type,
      n.host,
      n.category
    ])
    |> select([call: t, session: s, use_block: cb, target: n], %{
      tool_name: t.tool_name,
      harness: s.harness,
      block_type: cb.block_type,
      host: n.host,
      category: n.category
    })
    |> Repo.all()
  end

  @doc """
  The tools called under each skill or typed subagent
  (`tool_calls.attributed_kind`, ADR-0289): one row per kind, name, tool
  name, harness and use-block type, placed and filtered by the carrying
  request.
  """
  @spec attributed_tools(Filter.t()) :: [map()]
  def attributed_tools(%Filter{} = filter) do
    filter
    |> placed_calls()
    |> join(:left, [call: t], cb in ContentBlock, as: :use_block, on: cb.hash == t.use_block_hash)
    |> where(
      [call: t],
      t.attributed_kind in ["skill", "agent_type"] and not is_nil(t.attributed_name)
    )
    |> group_by([call: t, session: s, use_block: cb], [
      t.attributed_kind,
      t.attributed_name,
      t.tool_name,
      s.harness,
      cb.block_type
    ])
    |> select([call: t, session: s, use_block: cb], %{
      kind: t.attributed_kind,
      name: t.attributed_name,
      tool_name: t.tool_name,
      harness: s.harness,
      block_type: cb.block_type
    })
    |> Repo.all()
  end

  @doc """
  The models each typed subagent's own requests were dispatched to: the
  requests in scope whose derived agent was spawned by a call naming an
  agent type, through the spawn edge `agent_types/1` counts.
  """
  @spec agent_type_models(Filter.t()) :: [map()]
  def agent_type_models(%Filter{} = filter) do
    filter
    |> requests()
    |> join(:inner, [request: r], a in Agent, as: :agent, on: a.id == r.derived_agent_id)
    |> join(:inner, [agent: a], t in ToolCall,
      as: :spawn,
      on:
        t.session_id == a.session_id and t.tool_use_id == a.spawning_tool_use_id and
          t.invoked_kind == "agent_type" and not is_nil(t.invoked_name)
    )
    |> where([request: r], not is_nil(r.resolved_model) and not is_nil(r.backend_id))
    |> group_by([request: r, spawn: t], [t.invoked_name, r.resolved_model, r.backend_id])
    |> select([request: r, spawn: t], %{
      name: t.invoked_name,
      model: r.resolved_model,
      backend: r.backend_id
    })
    |> Repo.all()
  end

  @doc """
  Which clients sent which system-prompt fingerprint to which dispatched
  model: one row per fingerprint, derived session's harness (`session?`
  false when the request derived none), asserted application and release,
  model and backend. Read only when fingerprints are disclosed.
  """
  @spec prompt_edges(Filter.t()) :: [map()]
  def prompt_edges(%Filter{} = filter) do
    filter
    |> fingerprinted()
    |> join(:left, [request: r], s in Session, as: :session, on: s.id == r.derived_session_id)
    |> group_by([request: r, session: s, fingerprint: f], [
      f.system_fingerprint,
      s.harness,
      fragment("? IS NOT NULL", s.id),
      r.application_name,
      r.release,
      r.resolved_model,
      r.backend_id
    ])
    |> select([request: r, session: s, fingerprint: f], %{
      fingerprint: f.system_fingerprint,
      harness: s.harness,
      session?: fragment("? IS NOT NULL", s.id),
      application: r.application_name,
      release: r.release,
      model: r.resolved_model,
      backend: r.backend_id
    })
    |> Repo.all()
  end

  @doc """
  The tool definitions each asserted application's requests declared: one
  row per application, release and tool name, from the definition blocks
  attributed to its requests (what the composition's `tool_defs` counts).
  """
  @spec application_tools(Filter.t()) :: [map()]
  def application_tools(%Filter{} = filter) do
    from(a in TokenAttribution,
      join: r in RequestRecord,
      as: :request,
      on: r.id == a.gateway_request_id,
      left_join: k in Key,
      as: :key,
      on: k.id == r.virtual_key_id,
      join: c in ContentBlock,
      on: c.hash == a.block_hash,
      where:
        is_nil(a.superseded_by) and c.section == "tools" and not is_nil(c.tool_name) and
          not is_nil(r.application_name),
      group_by: [r.application_name, r.release, c.tool_name],
      select: %{application: r.application_name, release: r.release, tool_name: c.tool_name}
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:insights))
    |> Repo.all()
  end

  @doc """
  The backends whose provider ran each provider-executed tool call: one row
  per tool name, provider use-block type (`provider_use_types/0`) and
  backend, placed and filtered by the carrying request.
  """
  @spec provider_tools(Filter.t()) :: [map()]
  def provider_tools(%Filter{} = filter) do
    filter
    |> placed_calls()
    |> join(:inner, [call: t], cb in ContentBlock,
      as: :use_block,
      on: cb.hash == t.use_block_hash and cb.block_type in ^@provider_use_types
    )
    |> where([request: r], not is_nil(r.backend_id))
    |> group_by([call: t, use_block: cb, request: r], [t.tool_name, cb.block_type, r.backend_id])
    |> select([call: t, use_block: cb, request: r], %{
      tool_name: t.tool_name,
      block_type: cb.block_type,
      backend: r.backend_id
    })
    |> Repo.all()
  end

  @doc """
  The use-block types a provider writes when it ran the tool itself
  (`Ixway.Observe.Accretion`'s provider use types).
  """
  @spec provider_use_types() :: [String.t()]
  def provider_use_types, do: @provider_use_types

  # Calls joined to the request that carried their use half, with the
  # filter applied to that request: the placement the call-grain reports
  # make (`Ixway.Observe.NetworkUsage`, `agent_types/1`).
  defp placed_calls(filter) do
    from(t in ToolCall,
      as: :call,
      join: s in Session,
      as: :session,
      on: s.id == t.session_id,
      join: m in Message,
      on: m.id == coalesce(t.use_message_id, t.result_message_id),
      join: r in RequestRecord,
      as: :request,
      on: r.id == type(m.first_request_id, :binary_id),
      left_join: k in Key,
      as: :key,
      on: k.id == r.virtual_key_id,
      where: not is_nil(t.tool_name)
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:insights))
  end

  defp requests(filter) do
    from(r in RequestRecord,
      as: :request,
      left_join: k in Key,
      as: :key,
      on: k.id == r.virtual_key_id
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:insights))
  end

  defp usage_fields do
    %{
      requests: dynamic([request: r], count(r.id)),
      errors: dynamic([request: r], filter(count(r.id), r.status != "ok")),
      first_at: dynamic([request: r], type(min(r.requested_at), :utc_datetime_usec)),
      last_at: dynamic([request: r], type(max(r.requested_at), :utc_datetime_usec)),
      input_tokens: dynamic([request: r], type(sum(r.total_input_tokens), :integer)),
      output_tokens:
        dynamic(
          [request: r],
          type(sum(fragment("(?->>'output_tokens')::bigint", r.usage)), :integer)
        ),
      cost_usd:
        dynamic(
          [request: r],
          type(
            fragment(
              "sum(?) FILTER (WHERE NOT ? AND ? IS NOT NULL)",
              r.cost_usd,
              r.unpriced,
              r.cost_usd
            ),
            :decimal
          )
        ),
      # The part of `cost_usd` the pricing policy estimated (ADR-0300): an
      # API-equivalent amount, never an invoice, reported beside the total.
      estimated_cost_usd:
        dynamic(
          [request: r],
          type(
            fragment(
              "sum(?) FILTER (WHERE NOT ? AND ? IS NOT NULL AND ? = 'estimated_api_equivalent')",
              r.cost_usd,
              r.unpriced,
              r.cost_usd,
              r.cost_basis
            ),
            :decimal
          )
        ),
      unpriced: dynamic([request: r], filter(count(r.id), r.unpriced == true))
    }
  end
end
