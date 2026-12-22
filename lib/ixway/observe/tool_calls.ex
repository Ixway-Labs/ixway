defmodule Ixway.Observe.ToolCalls do
  @moduledoc """
  Pairs each `tool_use` in an accreted thread with the `tool_result` that
  answered it, and links spawn calls to the subagents they started.

  ## Absorption rides accretion, and only new rows

  A message row is minted once and shared by every request whose thread
  contains it, so its tool halves are absorbed exactly when the row is
  created. Either half can arrive first — accretion is order-independent —
  which is why both writes are upserts merging onto `(agent_id, tool_use_id)`
  rather than an insert followed by an update. A use with no result is a real
  state (an abandoned branch, a turn still running), not an incomplete row.

  ## Provider-executed MCP calls

  Anthropic's MCP connector (`mcp_tool_use` / `mcp_tool_result`) and OpenAI's
  (`mcp_call`) are calls the provider ran, so they carry no spawn, skill or
  program evidence. Their use half is stored as `mcp__<server>__<tool>` — the
  name every harness's own MCP calls take, which is what
  `Ixway.Observe.ToolSource` classifies — and the block type stays on the use
  block so a reader can tell the provider ran it. An `mcp_call` is one block
  holding both halves, so its extracted map carries the keys of each and
  absorption writes the use and the result onto the same row.

  ## Provider server tools

  OpenAI Responses' `web_search_call` (Codex's hosted search) is stored as a
  call named `web_search`, one block holding both halves like `mcp_call`:
  `status` `completed` is a success, `failed` an error, anything else no
  answer yet.

  Anthropic's server tools (`server_tool_use` named `web_search`,
  `web_fetch`, `code_execution`, …) are provider-executed calls too, answered
  by their own result blocks (`web_search_tool_result` and siblings). They
  pair the same way; an error result is one whose content is a
  `*_tool_result_error`. Their destinations are read separately, beside the
  use block (`Ixway.Observe.NetworkTargets`).

  ## Which calls are spawn calls is configuration, not a constant

  `Agent` and `Task` are Claude Code's names for it and were hardcoded here
  until ADR-0113. They are now the *default* of `classify.spawn_tools`, beside
  `classify.spawn_prompt_paths` — where in a call's `input` the child's brief
  sits. Both are operator settings for the same reason `classify.phrases` is:
  they name another vendor's product surface, they *will* break, and a
  deployment must be able to fix that without a release.

  Lemieux's `delegate` and its `tasks[].objective` briefs ship in those
  defaults too (ADR-0113's amendment). Nothing about them was guessable from
  Claude Code's spelling, which is the whole reason this is configuration —
  but Lemieux is a dependency of this project, not a client of it, so its verb
  is as much ixway's business as the reference harness's. A third harness is
  the operator's to name, and an override **replaces** these lists rather than
  extending them.

  ## Spawn linking, three methods

  The parent's history carries the spawn `tool_use` only on the request *after*
  the subagent finished, so linking cannot run at any single moment — it runs
  after every accretion that changed something and links whatever pairs now
  have both ends.

  * **`prompt_sha256`** (confidence `verified`): one of the call's briefs,
    hashed at absorption from bytes in hand, **equals** the child's first user
    text block's `text_sha256`. Both sides are identity-tier metadata, so this
    works in a deployment that retains no content — which is why it stays the
    strongest tier and why the hashes are stored rather than recomputed.
  * **`brief_contained`** (confidence `inferred`): the brief's text appears
    *within* the child's opening message. A harness that wraps the brief in a
    persona — which is the normal case, and what `delegate` does with an
    `objective` plus its acceptance criteria — can never produce hash
    equality, so byte equality is not evidence of absence. This tier needs
    stored content on both sides and is skipped where there is none; the
    `inferred` value has been in the `agents_spawn_confidence_known` check
    constraint since ADR-0026 and nothing wrote it until now.
  * **`accretion_order`** (confidence `temporal`): leftover unlinked calls and
    subagents are paired in order — the Nth spawn call to the Nth subagent.
    A stronger time-of-call ordering is not available here: the
    only timestamp a call has is its carrier's, which postdates the child. It
    stays **one-to-one** even though the other two tiers fan out: pairing a
    second child to a call on position alone would be inventing an edge, not
    weakening one. And it only ever uses a call **no agent claims yet**: a
    fan-out call stays a candidate for the evidenced tiers after its first
    child links, and the positional tier once read that as free. The second of
    two three-task `delegate` calls is in the parent's history only after its
    children finish, so on a live Lemieux session its three scouts derived
    first and were handed, one per pass, to the first call.

  The agent-side write is guarded on the agent being unlinked or linked only
  positionally, so concurrent derives converge instead of double-linking, and
  a positional link gives way to evidence for another call when that call
  arrives; the call it was wrongly paired with is pointed at one of its own
  children, or at none. A positional link never replaces another link.
  """

  import Ecto.Query

  alias Ixway.Chat.Canonical
  alias Ixway.Dialect.Responses.ToolOutcome

  alias Ixway.Efficiency.EvidenceExcerpt

  alias Ixway.Observe.{
    Agent,
    ContentBlock,
    InvocationAttribution,
    Invocations,
    Message,
    MessageBlock,
    NestedToolCall,
    NestedToolCalls,
    RawCapture,
    RequestBlock,
    RequestRecord,
    ToolCall,
    ToolCallOutcome,
    ToolOutcomes
  }

  alias Ixway.Operator.Settings
  alias Ixway.Repo

  # Every harness ixway ships knowing about: Claude Code's `Agent`/`Task` with
  # its brief at `input.prompt`, and Lemieux's `delegate` with one brief per
  # task. Lemieux is a dependency of this project rather than a third-party
  # client (ADR-0108), so an operator should no more have to name its verb than
  # Claude Code's. Codex's `spawn_agent` states no readable brief (its
  # `message` argument is encrypted), so its children link positionally. A
  # name here is only a *candidate* filter — a tool that
  # shares the name and spawns nothing costs a session nothing but a
  # candidate — so the list errs wide.
  @default_spawn_tools ~w(Agent Task delegate spawn_agent)

  @server_results ~w(web_search_tool_result web_fetch_tool_result code_execution_tool_result
                     bash_code_execution_tool_result text_editor_code_execution_tool_result
                     tool_search_tool_result)
  @default_spawn_prompt_paths ~w(prompt tasks[].objective)

  @doc """
  The tool names a deployment treats as spawning a subagent.

  `Agent`, `Task`, `delegate` and `spawn_agent` ship — the verbs of Claude
  Code, Lemieux and Codex. An operator names another without a release, and a value
  **replaces** this list rather than extending it, so an override that means to
  add one has to restate the defaults it still wants.
  """
  @spec spawn_tools() :: [String.t()]
  def spawn_tools do
    case Settings.value!("classify.spawn_tools") do
      [] -> @default_spawn_tools
      names -> names
    end
  end

  @doc """
  Where in a spawn call's `input` the child's brief sits.

  A path is dot-separated, and a `[]` segment means "each element of this
  array". Both shipped paths are read for every call: `prompt` is Claude
  Code's, `tasks[].objective` is Lemieux's, and a path matching nothing yields
  no brief — which costs a spawn its `verified` tier and no more, so reading
  both everywhere is free. A value replaces this list, like the one above.
  """
  @spec spawn_prompt_paths() :: [String.t()]
  def spawn_prompt_paths do
    case Settings.value!("classify.spawn_prompt_paths") do
      [] -> @default_spawn_prompt_paths
      paths -> paths
    end
  end

  @doc """
  Tool metadata for one raw wire block, or `nil` for any block that is not a
  tool half. Called by `Ixway.Observe.Accretion` during the message walk, so
  the vocabulary of tool blocks lives here rather than there.
  """
  @spec extract(block_type :: String.t(), raw :: term()) :: map() | nil
  def extract("tool_use", %{"id" => id} = raw) when is_binary(id) do
    %{
      use_id: id,
      name: tool_name(raw),
      prompt_sha256s: prompt_shas(raw),
      input_sha256: input_sha256(raw),
      program: NestedToolCalls.program(raw, &canonical_sha256/1),
      invoked: Invocations.of_tool_use(raw)
    }
  end

  def extract("tool_result", %{"tool_use_id" => id} = raw) when is_binary(id) do
    %{
      result_of: id,
      is_error: result_error(raw),
      result_sha256: result_sha256(raw),
      script: NestedToolCalls.script(raw)
    }
  end

  # Anthropic's MCP connector: the provider ran the call, and the two halves
  # arrive as their own blocks, so they pair like `tool_use`/`tool_result`.
  def extract("mcp_tool_use", %{"id" => id} = raw) when is_binary(id), do: provider_use(id, raw)

  def extract("mcp_tool_result", %{"tool_use_id" => id} = raw) when is_binary(id) do
    %{
      result_of: id,
      is_error: raw["is_error"] == true,
      result_sha256: result_sha256(raw),
      script: nil
    }
  end

  # OpenAI Responses' MCP connector: one item is the call and its answer.
  # The tool map then carries both halves' keys, so absorption writes the use
  # and the result onto one row with the same block as each side's anchor.
  # Without an `output` or `error` yet there is no answer to record.
  def extract("mcp_call", %{"id" => id} = raw) when is_binary(id) do
    use = provider_use(id, raw)

    if mcp_answered?(raw) do
      Map.merge(use, %{
        result_of: id,
        is_error: not is_nil(raw["error"]),
        result_sha256: result_sha256(raw),
        script: nil
      })
    else
      use
    end
  end

  # OpenAI Responses' hosted web search (Codex): one item is the call and,
  # once `status` settles, its answer, as for `mcp_call`. A search that has
  # neither completed nor failed has no answer to record.
  def extract("web_search_call", %{"id" => id} = raw) when is_binary(id) do
    use = provider_use(id, raw)

    case raw["status"] do
      status when status in ["completed", "failed"] ->
        Map.merge(use, %{
          result_of: id,
          is_error: status == "failed",
          result_sha256: result_sha256(raw),
          script: nil
        })

      _pending ->
        use
    end
  end

  def extract("server_tool_use", %{"id" => id} = raw) when is_binary(id),
    do: provider_use(id, raw)

  def extract(type, %{"tool_use_id" => id} = raw)
      when type in @server_results and is_binary(id) do
    %{
      result_of: id,
      is_error: server_error?(raw),
      result_sha256: result_sha256(raw),
      script: nil
    }
  end

  def extract(_block_type, _raw), do: nil

  @doc "The result block types of Anthropic's provider-executed server tools."
  @spec server_result_types() :: [String.t()]
  def server_result_types, do: @server_results

  defp server_error?(%{"content" => %{"type" => type}}) when is_binary(type),
    do: String.ends_with?(type, "_error")

  defp server_error?(_raw), do: false

  # Providers run these calls remotely, so none can be a spawn, a skill or a
  # code-mode program: only the identity and the digest of the arguments.
  defp provider_use(id, raw) do
    %{
      use_id: id,
      name: use_name(raw),
      prompt_sha256s: nil,
      input_sha256: input_sha256(raw),
      program: nil,
      invoked: nil
    }
  end

  defp mcp_answered?(raw), do: not is_nil(raw["output"]) or not is_nil(raw["error"])

  @doc """
  The name a use block is stored under. A provider-executed MCP call is
  qualified as `mcp__<server>__<tool>` from its `server_name` (Anthropic) or
  `server_label` (OpenAI), the spelling `Ixway.Observe.ToolSource` reads; any
  other block keeps its `name`.
  """
  @spec use_name(raw :: map()) :: String.t() | nil
  def use_name(%{"type" => "mcp_tool_use", "name" => name, "server_name" => server})
      when is_binary(name) and is_binary(server),
      do: "mcp__" <> server <> "__" <> name

  def use_name(%{"type" => "mcp_call", "name" => name, "server_label" => server})
      when is_binary(name) and is_binary(server),
      do: "mcp__" <> server <> "__" <> name

  def use_name(%{"type" => "web_search_call"}), do: "web_search"
  def use_name(raw), do: tool_name(raw)

  # A dialect whose results carry no error field states its own reading
  # beside the block (`Ixway.Dialect.Responses.ToolOutcome`): true, false, or
  # nil for unknown. Otherwise this is the Anthropic convention, where the
  # wire sends `is_error: null` for success and only an explicit true is an
  # error. Absence of a result stays NULL until a result exists at all.
  defp result_error(raw) do
    case Map.fetch(raw, ToolOutcome.key()) do
      {:ok, outcome} when is_boolean(outcome) or is_nil(outcome) -> outcome
      _absent -> raw["is_error"] == true
    end
  end

  @doc """
  Absorbs the tool halves carried by newly-created message rows, then links
  any spawns the new halves completed.
  """
  @spec absorb(rows :: [map()], agent_id :: Ecto.UUID.t(), session_id :: Ecto.UUID.t()) :: :ok
  def absorb([], _agent_id, _session_id), do: :ok

  def absorb(rows, agent_id, session_id) do
    halves =
      for row <- rows,
          block <- row.blocks,
          tool = block[:tool],
          not is_nil(tool),
          do: {row.id, block, tool}

    upsert_uses(halves, agent_id, session_id)
    upsert_results(halves, agent_id, session_id)
    NestedToolCalls.absorb(halves, agent_id, session_id)
    halves |> touched_use_ids() |> then(&ToolOutcomes.apply_direct(agent_id, &1))

    if halves != [], do: link_spawns(session_id)
    attribute(rows, halves, agent_id, session_id)
    :ok
  end

  # ADR-0289 decision 6. Scoped to the turns the new rows sit in: a skill-text
  # message carries no tool half yet still opens an activation. Inheritance is
  # session-wide but touches only subagent calls, and runs when a spawn link
  # may have formed or this agent's attribution just moved.
  defp attribute(rows, halves, agent_id, session_id) do
    # The opening row of a freshly minted turn is its own turn_id. When the
    # batch carries no tool halves and only that opening row names the turn,
    # it cannot have a call to attribute. A later row still selects its turn,
    # including one whose skill activation was stored on an earlier request.
    turn_ids =
      for %{id: id, turn_id: turn} <- rows,
          not is_nil(turn),
          halves != [] or id != turn,
          uniq: true,
          do: turn

    changed = InvocationAttribution.attribute_turns(agent_id, turn_ids)
    if halves != [] or changed > 0, do: InvocationAttribution.inherit(session_id)
    :ok
  end

  defp touched_use_ids(halves) do
    halves
    |> Enum.map(fn
      {_message, _block, %{use_id: id}} -> id
      {_message, _block, %{result_of: id}} -> id
    end)
    |> Enum.uniq()
  end

  defp upsert_uses(halves, agent_id, session_id) do
    rows =
      for {message_id, block, %{use_id: use_id} = tool} <- halves do
        base_row(agent_id, session_id, use_id)
        |> Map.merge(%{
          tool_name: tool.name,
          use_message_id: message_id,
          use_block_hash: block.hash,
          prompt_sha256s: tool.prompt_sha256s,
          input_sha256: tool[:input_sha256],
          invoked_kind: get_in(tool, [:invoked, :kind]),
          invoked_name: get_in(tool, [:invoked, :name])
        })
      end

    upsert(rows, [
      :tool_name,
      :use_message_id,
      :use_block_hash,
      :prompt_sha256s,
      :input_sha256,
      :invoked_kind,
      :invoked_name
    ])
  end

  defp upsert_results(halves, agent_id, session_id) do
    rows =
      for {message_id, block, %{result_of: use_id} = tool} <- halves do
        base_row(agent_id, session_id, use_id)
        |> Map.merge(%{
          result_message_id: message_id,
          result_block_hash: block.hash,
          is_error: tool.is_error,
          error_source: nil,
          result_sha256: tool[:result_sha256]
        })
      end

    # The wire's reading replaces any report-filled value; the report is
    # re-applied below if the wire still says nothing.
    upsert(rows, [
      :result_message_id,
      :result_block_hash,
      :is_error,
      :error_source,
      :result_sha256
    ])
  end

  defp base_row(agent_id, session_id, use_id) do
    now = DateTime.utc_now()

    %{
      id: Ecto.UUID.generate(),
      session_id: session_id,
      agent_id: agent_id,
      tool_use_id: use_id,
      inserted_at: now,
      updated_at: now
    }
  end

  defp upsert([], _replace), do: :ok

  defp upsert(rows, replace) do
    # ON CONFLICT refuses to touch the same row twice in one statement, and
    # FIFO is the accretion-wide rule anyway: the first occurrence of an id
    # is the one that names it.
    rows = Enum.uniq_by(rows, & &1.tool_use_id)

    Repo.insert_all(ToolCall, rows,
      on_conflict: {:replace, replace ++ [:updated_at]},
      conflict_target: [:agent_id, :tool_use_id]
    )

    :ok
  end

  @doc """
  Links unlinked subagents in a session to the Agent/Task calls that spawned
  them. Idempotent, and callable at any point in derivation order.
  """
  @spec link_spawns(session_id :: Ecto.UUID.t()) :: :ok
  def link_spawns(session_id) do
    case linkable_subagents(session_id) do
      [] -> :ok
      subagents -> link(subagents, spawn_candidates(session_id))
    end
  end

  defp link(_subagents, []), do: :ok

  defp link(subagents, calls) do
    openings = subagents |> Enum.map(& &1.id) |> openings()

    {links, leftover_calls, leftover_subagents} =
      Enum.reduce(subagents, {[], calls, []}, fn agent, {links, calls, unmatched} ->
        case match(Map.get(openings, agent.id), calls) do
          # Evidence for the call it is already positionally linked to: the
          # link stands, and nothing needs writing.
          {%{tool_use_id: same}, _method, _confidence} when same == agent.linked_to ->
            {links, calls, unmatched}

          {call, method, confidence} ->
            # A fan-out call keeps its place in `calls`: one `delegate` states
            # three briefs and spawns three agents, and the agent side of the
            # edge is many-to-one. Only the temporal tier below consumes a
            # candidate, because only it is positional.
            {[{call, agent, method, confidence} | links], calls, unmatched}

          # Already linked positionally and still no evidence: left as it is.
          nil when is_binary(agent.linked_to) ->
            {links, calls, unmatched}

          nil ->
            {links, calls, [agent | unmatched]}
        end
      end)

    temporal =
      leftover_subagents
      |> Enum.reverse()
      |> Enum.zip(unclaimed(leftover_calls, links))
      |> Enum.map(fn {agent, call} -> {call, agent, "accretion_order", "temporal"} end)

    Enum.each(links ++ temporal, &write_link/1)
    :ok
  end

  # The evidence ladder, strongest first. Hash equality needs no retained
  # content on either side and so is tried first even though the containment
  # tier would often also match; a tier that is weaker must never be able to
  # claim an edge the stronger one would have.
  defp match(nil, _calls), do: nil

  defp match(opening, calls) do
    verified =
      Enum.find(calls, fn call ->
        opening.sha && call.prompt_sha256s && opening.sha in call.prompt_sha256s
      end)

    cond do
      verified -> {verified, "prompt_sha256", "verified"}
      is_nil(opening.text) -> nil
      true -> contained(opening.text, calls)
    end
  end

  # The brief appears *within* the child's opening message. Read from the
  # stored brief text rather than from the hash, so this tier is silent in a
  # deployment that retains no content — which is the honest outcome, not a
  # degradation to be papered over with a weaker hash.
  defp contained(text, calls) do
    Enum.find_value(calls, fn call ->
      briefs = List.wrap(call.briefs)

      if Enum.any?(briefs, &(&1 != "" and String.contains?(text, &1))) do
        {call, "brief_contained", "inferred"}
      end
    end)
  end

  # A positional pairing only takes a call no agent claims: not one linked in
  # this pass, and not one an earlier pass linked. A fan-out call with
  # evidenced children is still a candidate for evidence, never for position.
  defp unclaimed(calls, links) do
    linked = for {call, _agent, _method, _confidence} <- links, into: MapSet.new(), do: call.id

    Enum.reject(calls, &(&1.claimed or MapSet.member?(linked, &1.id)))
  end

  defp write_link({call, agent, method, confidence}) do
    now = DateTime.utc_now()

    # Evidence may replace a positional link; position may only fill a gap.
    replaceable =
      if confidence == "temporal",
        do: dynamic([a], is_nil(a.spawning_tool_use_id)),
        else: dynamic([a], is_nil(a.spawning_tool_use_id) or a.spawn_confidence == "temporal")

    {claimed, _} =
      Repo.update_all(
        from(a in Agent, where: a.id == ^agent.id, where: ^replaceable),
        set: [
          spawning_tool_use_id: call.tool_use_id,
          spawn_method: method,
          spawn_confidence: confidence,
          updated_at: now
        ]
      )

    # The agent side is the guard: if a concurrent derive linked it first,
    # writing the call side here would create an edge the agent disagrees
    # with.
    if claimed == 1 do
      if is_binary(agent.linked_to) and agent.linked_to != call.tool_use_id,
        do: repoint(agent.linked_to, agent.id, now)

      Repo.update_all(
        from(t in ToolCall, where: t.id == ^call.id and is_nil(t.spawned_agent_id)),
        set: [spawned_agent_id: agent.id, updated_at: now]
      )
    end

    :ok
  end

  # A call that named an agent which has since been relinked elsewhere names
  # one of the agents still claiming it instead, or none.
  defp repoint(tool_use_id, agent_id, now) do
    Repo.all(
      from t in ToolCall,
        where: t.tool_use_id == ^tool_use_id and t.spawned_agent_id == ^agent_id,
        select: {t.id, t.session_id}
    )
    |> Enum.each(fn {call_id, session_id} ->
      other =
        Repo.one(
          from a in Agent,
            where: a.session_id == ^session_id and a.spawning_tool_use_id == ^tool_use_id,
            order_by: [asc: a.first_seen_at, asc: a.id],
            limit: 1,
            select: a.id
        )

      Repo.update_all(from(t in ToolCall, where: t.id == ^call_id),
        set: [spawned_agent_id: other, updated_at: now]
      )
    end)
  end

  # Subagents an edge may still be written for: unlinked ones, and ones
  # linked only positionally, which evidence may correct.
  defp linkable_subagents(session_id) do
    Repo.all(
      from a in Agent,
        where:
          a.session_id == ^session_id and a.kind == "subagent" and
            (is_nil(a.spawning_tool_use_id) or a.spawn_confidence == "temporal"),
        order_by: [asc: a.first_seen_at, asc: a.id],
        select: %{id: a.id, linked_to: a.spawning_tool_use_id}
    )
  end

  # Every spawn call of the session, linked or not: a fan-out call spawns
  # several agents, so being already linked no longer disqualifies a candidate
  # (`is_nil(t.spawned_agent_id)` was the filter until ADR-0113, and with it a
  # `delegate` of three tasks could only ever claim its first child).
  #
  # The brief *text* rides along beside the hashes, joined off the use block,
  # for the containment tier. It is NULL wherever content was not retained,
  # which is exactly where that tier declines.
  defp spawn_candidates(session_id) do
    Repo.all(
      from t in ToolCall,
        join: a in Agent,
        on: a.id == t.agent_id and a.kind in ["main", "subagent"],
        left_join: c in ContentBlock,
        on: c.hash == t.use_block_hash,
        where:
          t.session_id == ^session_id and t.tool_name in ^spawn_tools() and
            not is_nil(t.use_message_id),
        order_by: [asc: t.inserted_at, asc: t.id],
        select: %{
          id: t.id,
          tool_use_id: t.tool_use_id,
          prompt_sha256s: t.prompt_sha256s,
          content: c.content,
          claimed:
            fragment(
              "EXISTS (SELECT 1 FROM agents a2 WHERE a2.session_id = ? AND a2.spawning_tool_use_id = ?)",
              t.session_id,
              t.tool_use_id
            )
        }
    )
    |> Enum.map(fn call ->
      call |> Map.put(:briefs, stored_briefs(call.content)) |> Map.delete(:content)
    end)
  end

  # The briefs of a stored `tool_use` block, re-read through the *current*
  # configured paths. Deliberately not the hashes: those were computed under
  # whatever paths were configured when the call was absorbed, and re-reading
  # is what lets an operator fix a path and have history link on the next
  # accretion instead of after a reingest.
  defp stored_briefs(nil), do: []

  defp stored_briefs(content) do
    case Jason.decode(content) do
      {:ok, %{"input" => input}} ->
        Enum.flat_map(spawn_prompt_paths(), &briefs_at(input, &1))

      _undecodable_or_no_input ->
        []
    end
  end

  @doc """
  Each agent's opening: the hash of its first user text block, and that
  block's text where content was retained (otherwise `nil`).

  The spawning brief is a subagent's opening user message, so equality of the
  two hashes is the verified spawn edge and the brief appearing inside the
  text is the inferred one. `Ixway.Observe.SessionAgents` reads it for the
  same reason: to tell which of a fan-out call's tasks a child was given.
  """
  @spec openings(agent_ids :: [Ecto.UUID.t()]) :: %{
          Ecto.UUID.t() => %{sha: binary(), text: String.t() | nil}
        }
  def openings([]), do: %{}

  def openings(ids) do
    Repo.all(
      from m in Message,
        join: mb in MessageBlock,
        on: mb.message_id == m.id,
        join: c in ContentBlock,
        on: c.hash == mb.block_hash,
        where: m.agent_id in ^ids and m.role == "user" and c.block_type == "text",
        where: not is_nil(c.text_sha256),
        order_by: [asc: m.seq, asc: mb.position],
        select: %{agent_id: m.agent_id, sha: c.text_sha256, content: c.content}
    )
    |> Enum.reduce(%{}, fn row, acc ->
      Map.put_new(acc, row.agent_id, %{sha: row.sha, text: stored_text(row.content)})
    end)
  end

  # A stored text block's own text, not its canonical encoding: the encoding is
  # JSON, and comparing a plain brief against JSON-escaped bytes would make the
  # containment tier fail on any brief holding a quote or a newline.
  defp stored_text(nil), do: nil

  defp stored_text(content) do
    case Jason.decode(content) do
      {:ok, %{"text" => text}} when is_binary(text) -> text
      _undecodable -> nil
    end
  end

  @doc """
  Every tool call of one session, with what a reader asks of one: input and
  result size, error state, the turn it was issued in, the spawned agent if
  any, the two requests at either end of it, and the wall-clock span from
  the response that issued the call to the request that carried its result
  back.

  The span's near end is the producing request's `completed_at`, found
  through the output-side block walk; its far end is the `requested_at` of
  the first request, on the call's own agent and no earlier than the issue,
  that carried the result block back. Either can be absent — a corpus without
  output walks, a result that never came — and the duration is then NULL
  rather than a guess.

  The far end is found from the block, not from `result_message_id`. A
  harness that rewrites the head of its history on every request breaks the
  prefix chain each time, so accretion mints the same result into a new
  message on later requests and pairing moves the call onto the newest copy;
  that message's `first_request_id` is then the latest re-mint, not the
  return. On one real session it read 544 of 549 calls as a minute or
  more when the tools took a median 157ms. The carrier is the earliest of
  the request rows that stored the block and the messages minted holding it,
  because a result identical to an earlier one (an `ok`, a repeated plan) is
  stored once and is visible after that only through the messages.
  """
  @spec for_session(session_id :: Ecto.UUID.t()) :: [map()]
  def for_session(session_id) do
    rows =
      Repo.all(
        from t in ToolCall,
          left_join: rc in ContentBlock,
          on: rc.hash == t.result_block_hash,
          left_join: rm in Message,
          on: rm.id == t.result_message_id,
          left_join: rr in "gateway_requests",
          on: rr.id == type(rm.first_request_id, :binary_id),
          left_join: uc in ContentBlock,
          on: uc.hash == t.use_block_hash,
          left_join: um in Message,
          on: um.id == t.use_message_id,
          left_join: a in Agent,
          on: a.id == t.spawned_agent_id,
          where: t.session_id == ^session_id,
          order_by: [asc: t.inserted_at, asc: t.id],
          select: %{
            id: t.id,
            result_block_hash: t.result_block_hash,
            tool_use_id: t.tool_use_id,
            tool_name: t.tool_name,
            is_error: t.is_error,
            error_source: t.error_source,
            reported_error: t.reported_error,
            use_block_hash: t.use_block_hash,
            input_sha256: t.input_sha256,
            result_sha256: t.result_sha256,
            agent_id: type(t.agent_id, Ecto.UUID),
            # The turn the call was issued *in* — the use half's message
            # carries it, which is the same placement `calls_by_turn/1` uses,
            # so a call's detail and its dot on the ledger row agree.
            turn_id: type(um.turn_id, Ecto.UUID),
            resolved: not is_nil(t.result_message_id),
            input_chars: uc.char_len,
            result_chars: rc.char_len,
            result_at: type(rr.requested_at, :utc_datetime_usec),
            result_request_id: type(rr.id, Ecto.UUID),
            prompt_sha256s: t.prompt_sha256s,
            spawned_agent_id: t.spawned_agent_id,
            spawned_agent_key: a.agent_key
          }
      )

    issued = issued_at(session_id, rows)
    carriers = carriers(session_id, rows)
    reports = reports(rows)
    nested = nested_calls(rows)

    repeats = repeat_counts(rows)

    Enum.map(rows, fn row ->
      %{completed_at: issued_at, request_id: issued_request_id} =
        Map.get(issued, row.use_block_hash, %{completed_at: nil, request_id: nil})

      row
      |> put_carrier(carriers, issued_at)
      |> Map.put(:issued_at, issued_at)
      |> Map.put(:repeats, Map.get(repeats, {row.tool_name, row.input_sha256}, 1))
      |> Map.put(:issued_request_id, issued_request_id)
      |> Map.put(:reported, Map.get(reports, row.id))
      |> Map.put(:nested, Map.get(nested, row.id, []))
      |> then(&Map.put(&1, :duration_ms, duration_ms(issued_at, &1.result_at)))
      |> Map.update!(:prompt_sha256s, fn shas -> shas |> List.wrap() |> Enum.map(&hex/1) end)
      |> Map.update!(:input_sha256, &hex/1)
      |> Map.update!(:result_sha256, &hex/1)
      |> Map.drop([:use_block_hash, :result_block_hash])
    end)
  end

  @doc """
  The bounded arguments of one call of `session_id`, or `nil`.

  The block hash is resolved here from the session's own call row, never taken
  from the caller, so a call id of another session (or a malformed one) yields
  nothing. Authorizing content disclosure for the session is the caller's job.
  Returns `%{text:, truncated:}` or `nil` when the input is not retained.
  """
  @spec input_excerpt(Ecto.UUID.t(), term()) ::
          %{text: binary(), truncated: boolean()} | nil
  def input_excerpt(session_id, call_id) do
    with {:ok, call_id} <- Ecto.UUID.cast(call_id),
         hash when is_binary(hash) <-
           Repo.one(
             from t in ToolCall,
               where: t.id == ^call_id and t.session_id == ^session_id,
               select: t.use_block_hash
           ) do
      EvidenceExcerpt.read_tool_input(hash)
    else
      _ -> nil
    end
  end

  # How many calls in the session share a tool and an argument digest. A call
  # with no recorded digest has no identity to repeat, so it is never counted.
  defp repeat_counts(rows) do
    rows
    |> Enum.reject(&is_nil(&1.input_sha256))
    |> Enum.frequencies_by(&{&1.tool_name, &1.input_sha256})
  end

  # The first carrier of the call's result on its own agent, no earlier than
  # the issue. A call with no carrier keeps what its message says.
  # The calls a code-mode program made, in program order, with where each
  # outcome came from (ADR-0285, ADR-0286): the harness's report when it
  # stated one, else what the program printed, else nothing. Metadata only;
  # no program text is read.
  defp nested_calls([]), do: %{}

  defp nested_calls(rows) do
    ids = Enum.map(rows, & &1.id)

    reports =
      Repo.all(
        from o in ToolCallOutcome,
          join: n in NestedToolCall,
          on: n.id == o.nested_tool_call_id,
          where: n.tool_call_id in ^ids,
          order_by: [asc: o.inserted_at]
      )
      |> Map.new(&{&1.nested_tool_call_id, &1})

    Repo.all(
      from n in NestedToolCall,
        where: n.tool_call_id in ^ids,
        order_by: [asc: n.tool_call_id, asc: n.ordinal],
        select: %{
          id: n.id,
          tool_call_id: n.tool_call_id,
          ordinal: n.ordinal,
          tool_name: n.tool_name,
          is_error: n.is_error
        }
    )
    |> Enum.map(&put_report(&1, Map.get(reports, &1.id)))
    |> Enum.group_by(& &1.tool_call_id)
  end

  defp put_report(nested, report) do
    reported = report && ToolCallOutcome.error?(report)

    Map.merge(nested, %{
      exit_code: report && report.exit_code,
      duration_ms: report && report.duration_ms,
      source:
        cond do
          is_boolean(reported) and reported == nested.is_error -> "telemetry"
          is_boolean(nested.is_error) -> "printed"
          true -> nil
        end
    })
  end

  # What the harness reported for each call, when it did (ADR-0286).
  defp reports([]), do: %{}

  defp reports(rows) do
    ids = Enum.map(rows, & &1.id)

    Repo.all(
      from o in ToolCallOutcome,
        where: o.tool_call_id in ^ids,
        order_by: [asc: o.inserted_at],
        select:
          {o.tool_call_id,
           %{
             exit_code: o.exit_code,
             success: o.success,
             duration_ms: o.duration_ms,
             output_truncated: o.output_truncated
           }}
    )
    |> Map.new()
  end

  defp put_carrier(%{result_block_hash: nil} = row, _carriers, _issued_at), do: row

  defp put_carrier(row, carriers, issued_at) do
    carriers
    |> Map.get({row.result_block_hash, row.agent_id}, [])
    |> Enum.find(fn {at, _id} -> is_nil(issued_at) or DateTime.compare(at, issued_at) != :lt end)
    |> case do
      nil -> row
      {at, id} -> %{row | result_at: at, result_request_id: id}
    end
  end

  # Every request on which a result block entered a thread, by block and
  # agent, earliest first: the requests that stored it as input, and the
  # requests that minted a message holding it.
  defp carriers(session_id, rows) do
    hashes = rows |> Enum.map(& &1.result_block_hash) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    if hashes == [] do
      %{}
    else
      stored =
        Repo.all(
          from rb in RequestBlock,
            join: r in "gateway_requests",
            on: r.id == type(rb.gateway_request_id, :binary_id),
            where: rb.direction == "input" and rb.block_hash in ^hashes,
            where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
            select:
              {rb.block_hash, type(r.derived_agent_id, Ecto.UUID),
               type(r.requested_at, :utc_datetime_usec), type(r.id, Ecto.UUID)}
        )

      minted =
        Repo.all(
          from mb in MessageBlock,
            join: m in Message,
            on: m.id == mb.message_id,
            join: r in "gateway_requests",
            on: r.id == type(m.first_request_id, :binary_id),
            where: mb.block_hash in ^hashes,
            where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
            select:
              {mb.block_hash, type(m.agent_id, Ecto.UUID),
               type(r.requested_at, :utc_datetime_usec), type(r.id, Ecto.UUID)}
        )

      (stored ++ minted)
      |> Enum.group_by(fn {hash, agent, _at, _id} -> {hash, agent} end, fn {_h, _a, at, id} ->
        {at, id}
      end)
      |> Map.new(fn {key, found} ->
        {key,
         found
         |> Enum.uniq()
         |> Enum.sort_by(fn {at, id} -> {DateTime.to_unix(at, :microsecond), id} end)}
      end)
    end
  end

  defp hex(nil), do: nil
  defp hex(sha) when is_binary(sha), do: Base.encode16(sha, case: :lower)

  # When each call was issued: the completed_at of the request whose
  # output-side walk contains the use block. Settlement-written, so this is
  # readable regardless of derivation order — and absent entirely for
  # corpora seeded without output walks, which is a NULL span, not a zero.
  defp issued_at(session_id, rows) do
    hashes = for %{use_block_hash: hash} <- rows, not is_nil(hash), do: hash

    if hashes == [] do
      %{}
    else
      Repo.all(
        from rb in RequestBlock,
          join: r in "gateway_requests",
          on: r.id == type(rb.gateway_request_id, :binary_id),
          where: rb.direction == "output" and rb.block_hash in ^hashes,
          where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
          # The earliest producer by id as well as by clock: the detail names
          # the request an operator opens, so the row and the timestamp have
          # to come from the same one rather than from two aggregates that
          # can disagree when a block was emitted twice in one millisecond.
          distinct: rb.block_hash,
          order_by: [asc: rb.block_hash, asc: r.completed_at, asc: r.id],
          select:
            {rb.block_hash,
             %{
               completed_at: type(r.completed_at, :utc_datetime_usec),
               request_id: type(r.id, Ecto.UUID)
             }}
      )
      |> Map.new()
    end
  end

  defp duration_ms(%DateTime{} = issued, %DateTime{} = result),
    do: max(DateTime.diff(result, issued, :millisecond), 0)

  defp duration_ms(_issued, _result), do: nil

  @doc """
  Audit findings for `mix ixway.audit` (ADR-0015): the layer's invariants,
  checked against whatever traffic the database actually holds.

  Two are defects if they ever fire — a call whose halves sit in different
  agents' threads, and a spawn edge only one side of which was written. The
  third is coverage rather than defect: a thread `tool_result` block with no
  `tool_call` row means the thread accreted before this layer existed, and
  the finding names the repair (`mix ixway.reingest --reset-accretion`)
  instead of impersonating a bug. Results that repair cannot reach (nothing
  retained names their call) or that need none (their call is paired with a
  rewritten copy) are counted as notes instead.
  """
  @spec pairing_findings(since :: DateTime.t() | nil) :: [String.t() | {:note, String.t()}]
  def pairing_findings(since) do
    agent_mismatches(since) ++ asymmetric_spawns(since) ++ unpaired_results(since)
  end

  defp agent_mismatches(since) do
    Repo.all(
      from t in since_scope(ToolCall, since),
        left_join: use_message in Message,
        on: use_message.id == t.use_message_id,
        left_join: result_message in Message,
        on: result_message.id == t.result_message_id,
        where:
          use_message.agent_id != t.agent_id or
            result_message.agent_id != t.agent_id,
        select: t.tool_use_id
    )
    |> Enum.map(&"tool call #{&1} has a half in another agent's thread")
  end

  defp asymmetric_spawns(since) do
    forward =
      Repo.all(
        from t in since_scope(ToolCall, since),
          join: a in Agent,
          on: a.id == t.spawned_agent_id,
          where: a.spawning_tool_use_id != t.tool_use_id or a.session_id != t.session_id,
          select: t.tool_use_id
      )
      |> Enum.map(&"spawn edge #{&1} points at an agent that disagrees about its spawner")

    # The backward check asks whether the call an agent names *exists in its
    # session*, not whether that call points back at this agent. A fan-out
    # spawn has one `spawned_agent_id` and several children claiming it
    # (ADR-0113), so the stricter join reported every child after the first as
    # a broken edge — which is why the agent side is the authority and this
    # side only has to be reachable.
    backward =
      Repo.all(
        from a in since_scope(Agent, since),
          where: not is_nil(a.spawning_tool_use_id),
          left_join: t in ToolCall,
          on: t.session_id == a.session_id and t.tool_use_id == a.spawning_tool_use_id,
          where: is_nil(t.id),
          select: a.spawning_tool_use_id
      )
      |> Enum.map(&"agent claims spawner #{&1} but no such tool call exists in its session")

    forward ++ backward
  end

  # A thread result with no call row is one of three things, and only the
  # first is a gap a reingest closes:
  #
  #   * repairable: accreted before this layer, from a request whose call can
  #     still be read (stored content, a stored call id, or a raw capture).
  #   * restated: its call is paired, with another block. A harness that
  #     rewrites an old result (cleared, truncated) re-sends the same
  #     `tool_use_id` under new bytes, and FIFO names the call by the first.
  #   * unrecoverable: the block kept neither content nor a call id, and no
  #     request in its agent that carried it has a capture, so nothing left
  #     can say which call it answers (blocks settled before call metadata
  #     was stored beside them, with capture off).
  #
  # Only the repairable count is a finding; the other two are counted notes,
  # since no repair exists for them and a flag naming one would be false.
  defp unpaired_results(since) do
    %{total: total, restated: restated, unrecoverable: unrecoverable} =
      Repo.one(
        from mb in MessageBlock,
          as: :block,
          join: c in ContentBlock,
          as: :content,
          on: c.hash == mb.block_hash,
          join: m in Message,
          as: :message,
          on: m.id == mb.message_id,
          left_join: t in ToolCall,
          on: t.result_block_hash == mb.block_hash and t.agent_id == m.agent_id,
          where: c.block_type == "tool_result" and is_nil(t.id),
          where: ^since_filter(since),
          select: %{
            total: count(),
            restated:
              filter(
                count(),
                exists(
                  from t2 in ToolCall,
                    where:
                      t2.agent_id == parent_as(:message).agent_id and
                        t2.tool_use_id == parent_as(:content).tool_call_id,
                    select: 1
                )
              ),
            unrecoverable:
              filter(
                count(),
                is_nil(c.content) and is_nil(c.tool_call_id) and
                  not exists(
                    from rb in RequestBlock,
                      join: r in RequestRecord,
                      on: r.id == rb.gateway_request_id,
                      join: rc in RawCapture,
                      on: rc.gateway_request_id == r.id,
                      where:
                        rb.block_hash == parent_as(:block).block_hash and
                          r.derived_agent_id == parent_as(:message).agent_id,
                      select: 1
                  )
              )
          }
      )

    unpaired_findings(total - restated - unrecoverable, restated, unrecoverable)
  end

  defp unpaired_findings(repairable, restated, unrecoverable) do
    Enum.reject(
      [
        repairable > 0 &&
          "#{repairable} thread tool_result block(s) carry no tool_call row — accreted " <>
            "before the tool-call layer; `mix ixway.reingest --reset-accretion` rebuilds them",
        restated > 0 &&
          {:note,
           "#{restated} thread tool_result block(s) restate a result already paired with " <>
             "its call under other bytes (a harness rewrote it); not a gap"},
        unrecoverable > 0 &&
          {:note,
           "#{unrecoverable} thread tool_result block(s) kept no content, call id or " <>
             "capture, so no reingest can name their calls; Path omits those calls"}
      ],
      &(&1 == false)
    )
  end

  defp since_scope(queryable, nil), do: queryable
  defp since_scope(queryable, since), do: from(r in queryable, where: r.inserted_at >= ^since)

  # The message binding sits mid-join, where a scoped source cannot: `true`
  # rather than a second query shape when unscoped, same reasoning as
  # `Tree.request_filter/1`.
  defp since_filter(nil), do: true
  defp since_filter(since), do: dynamic([_mb, _c, m], m.inserted_at >= ^since)

  defp tool_name(%{"name" => name}) when is_binary(name), do: name
  defp tool_name(_raw), do: nil

  # Every brief the configured paths reach, hashed while the bytes are in hand.
  # `nil` rather than `[]` when there are none, so "this call states no brief"
  # and "this row predates the column" read the same to the linker — and a
  # Postgres array column distinguishes them anyway.
  defp prompt_shas(%{"input" => input}) when is_map(input) do
    case Enum.flat_map(spawn_prompt_paths(), &briefs_at(input, &1)) do
      [] -> nil
      briefs -> Enum.map(briefs, &:crypto.hash(:sha256, &1))
    end
  end

  defp prompt_shas(_raw), do: nil

  @backfill_batch 1_000
  @write_input_digests """
  UPDATE tool_calls t SET input_sha256 = d.sha, updated_at = now()
  FROM unnest($1::uuid[], $2::bytea[]) AS d(id, sha)
  WHERE t.id = d.id AND t.input_sha256 IS NULL
  """
  @write_result_digests """
  UPDATE tool_calls t SET result_sha256 = d.sha, updated_at = now()
  FROM unnest($1::uuid[], $2::bytea[]) AS d(id, sha)
  WHERE t.id = d.id AND t.result_sha256 IS NULL
  """

  @doc """
  Fills `input_sha256` and `result_sha256` for calls accreted before they
  existed, from content that is still retained. Visits at most `limit` calls
  in id order and returns how many were visited and filled. A call whose
  content is omitted, forgotten or undecodable keeps NULL (unknown).
  Idempotent: only NULL digests are written.
  """
  @spec backfill_digests(limit :: pos_integer(), dry_run :: boolean()) :: %{
          visited: non_neg_integer(),
          inputs: non_neg_integer(),
          results: non_neg_integer()
        }
  def backfill_digests(limit, dry_run \\ false) when is_integer(limit) and limit > 0,
    do: backfill_digests(nil, limit, dry_run, %{visited: 0, inputs: 0, results: 0})

  defp backfill_digests(_after, remaining, _dry_run, acc) when remaining <= 0, do: acc

  defp backfill_digests(after_id, remaining, dry_run, acc) do
    batch = missing_digests(after_id, min(remaining, @backfill_batch))

    case batch do
      [] ->
        acc

      rows ->
        inputs = digests(rows, :use_content, &input_sha256/1)
        results = digests(rows, :result_content, &result_sha256/1)

        unless dry_run do
          write_digests(inputs, :input)
          write_digests(results, :result)
        end

        acc = %{
          visited: acc.visited + length(rows),
          inputs: acc.inputs + length(inputs),
          results: acc.results + length(results)
        }

        backfill_digests(List.last(rows).id, remaining - length(rows), dry_run, acc)
    end
  end

  # Content is read only for a digest still missing, and only while retained.
  defp missing_digests(after_id, size) do
    query =
      from t in ToolCall,
        left_join: u in ContentBlock,
        on: u.hash == t.use_block_hash,
        left_join: r in ContentBlock,
        on: r.hash == t.result_block_hash,
        where:
          fragment(
            "(? IS NULL AND ? IS NOT NULL) OR (? IS NULL AND ? IS NOT NULL)",
            t.input_sha256,
            t.use_block_hash,
            t.result_sha256,
            t.result_block_hash
          ),
        order_by: t.id,
        limit: ^size,
        select: %{
          id: t.id,
          use_content:
            fragment(
              "CASE WHEN ? IS NULL AND NOT ? AND ? IS NULL THEN ? END",
              t.input_sha256,
              u.content_omitted,
              u.content_forgotten_at,
              u.content
            ),
          result_content:
            fragment(
              "CASE WHEN ? IS NULL AND NOT ? AND ? IS NULL THEN ? END",
              t.result_sha256,
              r.content_omitted,
              r.content_forgotten_at,
              r.content
            )
        }

    query
    |> then(&if(after_id, do: where(&1, [t], t.id > ^after_id), else: &1))
    |> Repo.all(timeout: 30_000)
  end

  defp digests(rows, field, digest) do
    for row <- rows,
        content = Map.fetch!(row, field),
        is_binary(content),
        {:ok, %{} = raw} <- [Jason.decode(content)],
        sha = digest.(raw),
        is_binary(sha),
        do: {row.id, sha}
  end

  defp write_digests([], _column), do: :ok

  defp write_digests(pairs, :input),
    do: Repo.query!(@write_input_digests, digest_params(pairs), timeout: 30_000)

  defp write_digests(pairs, :result),
    do: Repo.query!(@write_result_digests, digest_params(pairs), timeout: 30_000)

  defp digest_params(pairs) do
    {ids, shas} = Enum.unzip(pairs)
    [Enum.map(ids, &Ecto.UUID.dump!/1), shas]
  end

  @doc """
  SHA-256 of a call's `input` in canonical JSON, or `nil` without one.

  The `tool_use` block hash names the call, and its `id` differs on every call,
  so it cannot say whether two calls asked for the same thing. This digest can:
  equal digests under one agent and tool name are the same requested
  operation. It is metadata computed from bytes in hand, like `prompt_sha256s`,
  so the comparison works where no content is retained.
  """
  @spec input_sha256(raw :: map()) :: binary() | nil
  def input_sha256(%{"input" => input}) when not is_nil(input), do: canonical_sha256(input)

  def input_sha256(%{"type" => "mcp_call", "arguments" => arguments}),
    do: arguments |> Canonical.decode_arguments() |> canonical_sha256()

  def input_sha256(%{"type" => "web_search_call", "action" => action}) when is_map(action),
    do: canonical_sha256(action)

  def input_sha256(_raw), do: nil

  @doc """
  SHA-256 of a result's `content` in canonical JSON, without the `tool_use_id`
  that differs on every call, so repeated identical answers compare equal.
  """
  @spec result_sha256(raw :: map()) :: binary()
  def result_sha256(%{"type" => "mcp_call"} = raw),
    do: canonical_sha256(%{"error" => raw["error"], "output" => raw["output"]})

  def result_sha256(%{"type" => "web_search_call"} = raw),
    do: canonical_sha256(%{"status" => raw["status"]})

  def result_sha256(raw), do: canonical_sha256(Map.get(raw, "content"))

  # Object keys sorted, no insignificant whitespace: the digest depends on the
  # decoded value, never on the harness's key order or spacing.
  defp canonical_sha256(value), do: :crypto.hash(:sha256, canonical(value))

  defp canonical(map) when is_map(map) do
    pairs =
      map
      |> Enum.map(fn {key, value} -> {to_string(key), value} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_intersperse(",", fn {key, value} ->
        [Jason.encode!(key), ":", canonical(value)]
      end)

    ["{", pairs, "}"]
  end

  defp canonical(list) when is_list(list),
    do: ["[", Enum.map_intersperse(list, ",", &canonical/1), "]"]

  defp canonical(value), do: Jason.encode!(value)

  @doc """
  Every brief a path reaches inside one call's `input`.

  A `[]` segment fans out over an array, so `tasks[].objective` yields one
  brief per task. Anything the path does not reach, and anything it reaches
  that is not a string, yields nothing — a path is evidence when it matches
  and silence when it does not, never a guess at a neighbouring field.
  """
  @spec briefs_at(input :: term(), path :: String.t()) :: [String.t()]
  def briefs_at(input, path), do: path |> String.split(".") |> walk_path(input)

  defp walk_path([], value) when is_binary(value), do: [value]
  defp walk_path([], _value), do: []

  defp walk_path(["" | rest], value), do: walk_path(rest, value)

  defp walk_path([segment | rest], value) when is_map(value) do
    case String.split(segment, "[]", parts: 2) do
      [key, ""] -> value |> Map.get(key) |> List.wrap() |> Enum.flat_map(&walk_path(rest, &1))
      [key] -> walk_path(rest, Map.get(value, key))
    end
  end

  defp walk_path(_path, _value), do: []
end
