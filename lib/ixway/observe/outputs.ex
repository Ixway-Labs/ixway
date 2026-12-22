defmodule Ixway.Observe.Outputs do
  @moduledoc """
  Derives `outputs` and `output_attributions` (ADR-0067) from the tool calls
  a session accreted and the content in hand, and reads them back for the
  session page, the Insights ledger and `mix ixway.audit`.

  ## Derivation rides accretion, on completed calls with content

  `absorb/2` runs after `Ixway.Observe.ToolCalls.absorb/3` on the same new
  rows, so an output is minted the moment the request carrying a call's
  *result* accretes — the use replays in the same history, so both halves
  are in hand. Only calls with both halves and both payloads are read: a
  metadata-only deployment (`content_omitted`), a capture-off key (no body
  to accrete), or a payload the retention sweep has forgotten mints
  nothing, and that is the Tier 0 posture — counts by tool stay readable
  off `tool_calls`; locators are never guessed.

  ## Three tiers, decided here

  Tier 1 (locators, repository, branch, normalized paths) is what a
  content-retaining deployment gets. Tier 2 (`title`, `evidence` — commit
  subjects, PR titles, the matched result line) is gated on the
  `outputs.free_text` setting, read once per derive. Home prefixes are
  stripped and paths made repo-relative by the parsers before any row is
  built; nothing here redacts after the fact.

  ## Identity survives a reset

  An output is unique on `(project, kind, locator)` — one row for a sha
  however many byte-identical turns carry it — with a path additionally
  scoped to its workspace and a command-only locator scoped to its
  producing call. Row pointers (`agent_id`, `turn_id`, `tool_call_id`)
  nilify when `mix ixway.reingest --reset-accretion` clears a thread;
  `(session_id, tool_use_id)` is the durable anchor and `re_anchor/1`
  re-points the pointers on the next derive, so "reingest twice, identical
  outputs" holds by construction rather than by luck.

  ## Repository resolution

  A `gh pr create` URL names its repository exactly; a push line names it
  from `To <remote>`; a commit alone names nothing. Once a session knows
  exactly one repository, `fill_repository/1` gives it to the session's
  commit, merge and file outputs that have none — the final state is the
  same whichever order the calls derived in.
  """

  import Ecto.Query

  alias Ixway.Observe.{
    Agent,
    Blocks,
    ContentBlock,
    Message,
    Output,
    OutputAttribution,
    ToolCall
  }

  alias Ixway.Observe.Blocks.Sequence

  alias Ixway.Observe.Outputs.Parsers
  alias Ixway.Operator.Settings
  alias Ixway.Repo

  @setting "outputs.free_text"
  @external_links "outputs.external_links"
  @repository_filled_kinds ~w(commit merge file)

  @locator_conflict {:unsafe_fragment,
                     "(project_id, kind, locator) WHERE locator_kind IN ('sha', 'url', 'key')"}
  @path_conflict {:unsafe_fragment,
                  "(project_id, kind, coalesce(workspace, ''), locator) WHERE locator_kind = 'path'"}
  @command_conflict {:unsafe_fragment,
                     "(session_id, tool_use_id, kind) WHERE locator_kind = 'command'"}

  @doc """
  Derives outputs for the tool halves carried by newly-created message rows
  — the `Ixway.Observe.Accretion` hook, mirroring `ToolCalls.absorb/3`.
  """
  @spec absorb(rows :: [map()], session_id :: Ecto.UUID.t()) :: :ok
  def absorb(rows, session_id) do
    ids =
      for row <- rows,
          block <- row.blocks,
          tool = block[:tool],
          not is_nil(tool),
          uniq: true,
          do: tool[:use_id] || tool[:result_of]

    if ids != [], do: derive(session_id, ids)
    :ok
  end

  @doc """
  Derives outputs for one session's completed calls — the named
  `tool_use_id`s, or every call with `:all` (the backfill). Idempotent:
  running it twice leaves the same rows.
  """
  @spec derive(session_id :: Ecto.UUID.t(), scope :: [String.t()] | :all) ::
          {:ok, non_neg_integer()}
  def derive(session_id, scope) do
    calls = load_calls(session_id, scope)

    if calls == [] do
      {:ok, 0}
    else
      free_text? = free_text?()
      repository = session_repository(session_id)

      {minted, _envs} =
        Enum.reduce(calls, {0, %{}}, fn call, {minted, envs} ->
          {env, envs} = env_for(call.request_id, envs)

          candidates =
            call
            |> Parsers.parse(env)
            |> Enum.map(&resolve_merge(&1, repository))
            |> Enum.map(&tier(&1, free_text?))

          Enum.each(candidates, &write(&1, call, env))
          {minted + length(candidates), envs}
        end)

      re_anchor(session_id)
      fill_repository(session_id)
      {:ok, minted}
    end
  end

  @doc "Whether Tier 2 free text (`title`, `evidence`) is stored — the `outputs.free_text` setting."
  @spec free_text?() :: boolean()
  def free_text? do
    case Settings.resolve(@setting) do
      {:ok, %{value: value}} when is_boolean(value) -> value
      _unknown -> true
    end
  end

  @doc """
  Whether an `http(s)` locator renders as a link out of the dashboard — the
  `outputs.external_links` setting, off by default: a locator is captured
  content served to operators, so linking to it is the project's decision
  (ADR-0067). A path never links out either way.
  """
  @spec external_links?() :: boolean()
  def external_links? do
    case Settings.resolve(@external_links) do
      {:ok, %{value: value}} when is_boolean(value) -> value
      _unknown -> false
    end
  end

  # -- loading ----------------------------------------------------------------

  # Completed calls with both payloads, in accretion order: agent by first
  # sight, then the use message's position in its thread. The result's
  # carrier request dates the output and names the project.
  defp load_calls(session_id, scope) do
    from(t in ToolCall,
      join: u in ContentBlock,
      on: u.hash == t.use_block_hash,
      join: r in ContentBlock,
      on: r.hash == t.result_block_hash,
      join: um in Message,
      on: um.id == t.use_message_id,
      join: rm in Message,
      on: rm.id == t.result_message_id,
      join: a in Agent,
      on: a.id == t.agent_id,
      join: g in "gateway_requests",
      on: g.id == type(rm.first_request_id, :binary_id),
      where: t.session_id == ^session_id,
      where: not is_nil(u.content) and not is_nil(r.content),
      order_by: [asc: a.first_seen_at, asc: um.seq, asc: t.tool_use_id],
      select: %{
        id: t.id,
        session_id: t.session_id,
        tool_use_id: t.tool_use_id,
        name: t.tool_name,
        is_error: t.is_error,
        agent_id: t.agent_id,
        turn_id: um.turn_id,
        use_content: u.content,
        result_content: r.content,
        request_id: type(rm.first_request_id, Ecto.UUID),
        project_id: type(g.project_id, Ecto.UUID),
        observed_at: type(coalesce(g.completed_at, g.requested_at), :utc_datetime_usec)
      }
    )
    |> scope_calls(scope)
    |> Repo.all()
    |> Enum.map(&decode_call/1)
  end

  defp scope_calls(query, :all), do: query
  defp scope_calls(query, ids), do: from(t in query, where: t.tool_use_id in ^ids)

  defp decode_call(call) do
    use = decode(call.use_content)
    result = decode(call.result_content)

    call
    |> Map.merge(%{
      input: (is_map(use) && use["input"]) || %{},
      result: result_text(result),
      error?: call.is_error == true
    })
    |> Map.drop([:use_content, :result_content, :is_error])
  end

  defp decode(binary) do
    case Jason.decode(binary) do
      {:ok, decoded} -> decoded
      _undecodable -> %{}
    end
  end

  # A Responses output keeps its own `input_text` parts — a Codex code-mode
  # result is a list of them (ADR-0285).
  defp result_text(%{"content" => content}) do
    for %{"type" => type, "text" => text} when type in ["text", "input_text"] <-
          Blocks.lift_content(content),
        into: "",
        do: text <> "\n"
  end

  defp result_text(_result), do: ""

  # The producing request's system prompt, read once per request per derive.
  defp env_for(request_id, envs) do
    case Map.fetch(envs, request_id) do
      {:ok, env} -> {env, envs}
      :error -> {system_env(request_id), envs}
    end
    |> then(fn {env, envs} -> {env, Map.put(envs, request_id, env)} end)
  end

  defp system_env(nil), do: Parsers.env([])

  defp system_env(request_id) do
    request_id
    |> Sequence.input_query()
    |> join(:inner, [v], c in ContentBlock, on: c.hash == v.block_hash)
    |> where([v, c], v.section == "system" and not is_nil(c.content))
    |> select([_v, c], c.content)
    |> Repo.all()
    |> Enum.flat_map(fn content ->
      case decode(content) do
        %{"text" => text} when is_binary(text) -> [text]
        _other -> []
      end
    end)
    |> Parsers.env()
  end

  # -- shaping ----------------------------------------------------------------

  # A merge by number becomes a URL once the session knows its repository.
  defp resolve_merge(%{kind: "merge", pr_number: number} = candidate, repository)
       when is_binary(repository) do
    candidate
    |> Map.merge(%{
      locator_kind: "url",
      locator: "https://#{repository}/pull/#{number}",
      repository: repository
    })
    |> Map.delete(:pr_number)
  end

  defp resolve_merge(candidate, _repository), do: Map.delete(candidate, :pr_number)

  defp tier(candidate, true), do: candidate
  defp tier(candidate, false), do: %{candidate | title: nil, evidence: %{}}

  # -- writing ----------------------------------------------------------------

  defp write(candidate, call, env) do
    now = DateTime.utc_now()

    row = %{
      id: Ecto.UUID.generate(),
      project_id: call.project_id,
      session_id: call.session_id,
      agent_id: call.agent_id,
      turn_id: call.turn_id,
      tool_call_id: call.id,
      tool_use_id: call.tool_use_id,
      kind: candidate.kind,
      locator_kind: candidate.locator_kind,
      locator: candidate.locator,
      repository: candidate.repository,
      workspace: Parsers.workspace(env.cwd),
      branch: candidate.branch,
      title: candidate.title,
      provenance: candidate.provenance,
      confidence: candidate.confidence,
      evidence: candidate.evidence,
      observed_at: call.observed_at,
      inserted_at: now,
      updated_at: now
    }

    output_id = upsert_output(row)
    attribute(output_id, row, candidate.role, now)

    # A merge also lands on the pull request it merged, when that is known.
    if candidate.kind == "merge" and candidate.locator_kind == "url" do
      case existing_id(%{row | kind: "pull_request"}) do
        nil -> :ok
        pr_id -> attribute(pr_id, row, "merged", now)
      end
    end

    :ok
  end

  defp upsert_output(row) do
    {count, returned} =
      Repo.insert_all(Output, [row],
        on_conflict: :nothing,
        conflict_target: conflict_target(row.locator_kind),
        returning: [:id]
      )

    case {count, returned} do
      {1, [%{id: id}]} ->
        id

      _conflict ->
        id = existing_id(row)
        enrich(id, row)
        id
    end
  end

  defp conflict_target("path"), do: @path_conflict
  defp conflict_target("command"), do: @command_conflict
  defp conflict_target(_locator), do: @locator_conflict

  defp existing_id(%{locator_kind: "command"} = row) do
    Repo.one(
      from o in Output,
        where:
          o.session_id == ^row.session_id and o.tool_use_id == ^row.tool_use_id and
            o.kind == ^row.kind and o.locator_kind == "command",
        select: o.id
    )
  end

  defp existing_id(%{locator_kind: "path"} = row) do
    workspace = row.workspace || ""

    Repo.one(
      from o in Output,
        where:
          o.project_id == ^row.project_id and o.kind == ^row.kind and
            o.locator == ^row.locator and o.locator_kind == "path" and
            coalesce(o.workspace, "") == ^workspace,
        select: o.id
    )
  end

  defp existing_id(row) do
    Repo.one(
      from o in Output,
        where:
          o.project_id == ^row.project_id and o.kind == ^row.kind and
            o.locator == ^row.locator and o.locator_kind in ~w(sha url key),
        select: o.id
    )
  end

  # A later sighting can know more than the first — a push line names the
  # repository a bare commit could not — so nil columns fill, and nothing
  # already known is overwritten.
  defp enrich(nil, _row), do: :ok

  defp enrich(id, row) do
    Enum.each([:repository, :branch, :title], fn field ->
      case Map.get(row, field) do
        nil ->
          :ok

        value ->
          Repo.update_all(
            from(o in Output, where: o.id == ^id and is_nil(field(o, ^field))),
            set: [{field, value}, {:updated_at, row.updated_at}]
          )
      end
    end)
  end

  defp attribute(output_id, row, role, now) do
    Repo.insert_all(
      OutputAttribution,
      [
        %{
          id: Ecto.UUID.generate(),
          output_id: output_id,
          session_id: row.session_id,
          tool_use_id: row.tool_use_id,
          turn_id: row.turn_id,
          tool_call_id: row.tool_call_id,
          role: role,
          inserted_at: now
        }
      ],
      on_conflict: :nothing,
      conflict_target: [:output_id, :session_id, :tool_use_id, :role]
    )

    :ok
  end

  # Re-points row pointers a thread reset nilified, by the durable anchor.
  defp re_anchor(session_id) do
    Repo.update_all(
      from(o in Output,
        join: t in ToolCall,
        on: t.session_id == o.session_id and t.tool_use_id == o.tool_use_id,
        left_join: m in Message,
        on: m.id == t.use_message_id,
        where: o.session_id == ^session_id and is_nil(o.tool_call_id),
        update: [set: [tool_call_id: t.id, agent_id: t.agent_id, turn_id: m.turn_id]]
      ),
      []
    )

    Repo.update_all(
      from(at in OutputAttribution,
        join: t in ToolCall,
        on: t.session_id == at.session_id and t.tool_use_id == at.tool_use_id,
        left_join: m in Message,
        on: m.id == t.use_message_id,
        where: at.session_id == ^session_id and is_nil(at.tool_call_id),
        update: [set: [tool_call_id: t.id, turn_id: m.turn_id]]
      ),
      []
    )

    :ok
  end

  defp session_repository(session_id) do
    case Repo.all(
           from o in Output,
             where: o.session_id == ^session_id and not is_nil(o.repository),
             distinct: true,
             select: o.repository
         ) do
      [repository] -> repository
      _none_or_several -> nil
    end
  end

  defp fill_repository(session_id) do
    case session_repository(session_id) do
      nil ->
        :ok

      repository ->
        Repo.update_all(
          from(o in Output,
            where:
              o.session_id == ^session_id and is_nil(o.repository) and
                o.kind in @repository_filled_kinds
          ),
          set: [repository: repository]
        )

        :ok
    end
  end

  # -- reading ----------------------------------------------------------------

  @typedoc "One output as a session or ledger reads it: the row plus where it links."
  @type view :: %{
          id: Ecto.UUID.t(),
          kind: String.t(),
          locator_kind: String.t(),
          locator: String.t(),
          repository: String.t() | nil,
          branch: String.t() | nil,
          title: String.t() | nil,
          confidence: String.t(),
          provenance: String.t(),
          turn_id: Ecto.UUID.t() | nil,
          tool_call_id: Ecto.UUID.t() | nil,
          role: String.t(),
          href: String.t() | nil
        }

  @doc """
  Every attribution in one session, each with its output — one row per
  (output, turn, role), in observation order. The session page groups
  these by turn for its chips and by output for its strip.
  """
  @spec for_session(session_id :: Ecto.UUID.t()) :: [view()]
  def for_session(session_id) do
    Repo.all(
      from at in OutputAttribution,
        join: o in Output,
        on: o.id == at.output_id,
        where: at.session_id == ^session_id,
        order_by: [asc: o.observed_at, asc: o.inserted_at, asc: at.role],
        select: %{
          id: type(o.id, Ecto.UUID),
          kind: o.kind,
          locator_kind: o.locator_kind,
          locator: o.locator,
          repository: o.repository,
          branch: o.branch,
          title: o.title,
          confidence: o.confidence,
          provenance: o.provenance,
          turn_id: type(at.turn_id, Ecto.UUID),
          tool_call_id: type(at.tool_call_id, Ecto.UUID),
          role: at.role
        }
    )
    |> with_hrefs()
  end

  @doc """
  The outputs behind a set of tool calls, keyed by `tool_call_id` — the
  Insights ledger's join from a work product to its durable output while
  `work_products.output_id` waits for the labeler. Where a call
  produced several (a commit that was also pushed), the first by kind and
  role wins.
  """
  @spec by_tool_call(tool_call_ids :: [Ecto.UUID.t()]) :: %{Ecto.UUID.t() => view()}
  def by_tool_call([]), do: %{}

  def by_tool_call(tool_call_ids) do
    Repo.all(
      from at in OutputAttribution,
        join: o in Output,
        on: o.id == at.output_id,
        where: at.tool_call_id in ^tool_call_ids,
        order_by: [asc: o.kind, asc: at.role, asc: o.inserted_at],
        select: %{
          id: type(o.id, Ecto.UUID),
          kind: o.kind,
          locator_kind: o.locator_kind,
          locator: o.locator,
          repository: o.repository,
          branch: o.branch,
          title: o.title,
          confidence: o.confidence,
          provenance: o.provenance,
          turn_id: type(at.turn_id, Ecto.UUID),
          tool_call_id: type(at.tool_call_id, Ecto.UUID),
          role: at.role
        }
    )
    |> with_hrefs()
    |> Enum.reduce(%{}, fn row, acc -> Map.put_new(acc, row.tool_call_id, row) end)
  end

  @doc """
  Each row with its `href`: the external URL when the project opted in
  (`external_links?/0`), else `nil`. One setting read per call, not per row.
  """
  @spec with_hrefs(rows :: [map()]) :: [map()]
  def with_hrefs(rows) do
    if external_links?(),
      do: Enum.map(rows, &Map.put(&1, :href, external_url(&1))),
      else: Enum.map(rows, &Map.put(&1, :href, nil))
  end

  @doc """
  Outputs by id, keyed by id — the ledger's join from a work product the
  labeler linked (`work_products.output_id`). `role` is the producing
  attribution's when there is one, else `produced`.
  """
  @spec by_id(ids :: [Ecto.UUID.t()]) :: %{Ecto.UUID.t() => view()}
  def by_id([]), do: %{}

  def by_id(ids) do
    Repo.all(
      from o in Output,
        left_join: at in OutputAttribution,
        on: at.output_id == o.id and at.role in ~w(produced opened edited),
        where: o.id in ^ids,
        order_by: [asc: o.id, asc: at.inserted_at],
        select: %{
          id: type(o.id, Ecto.UUID),
          kind: o.kind,
          locator_kind: o.locator_kind,
          locator: o.locator,
          repository: o.repository,
          branch: o.branch,
          title: o.title,
          confidence: o.confidence,
          provenance: o.provenance,
          turn_id: type(o.turn_id, Ecto.UUID),
          tool_call_id: type(o.tool_call_id, Ecto.UUID),
          role: coalesce(at.role, "produced")
        }
    )
    |> with_hrefs()
    |> Enum.reduce(%{}, fn row, acc -> Map.put_new(acc, row.id, row) end)
  end

  @doc """
  Where an output lives outside ixway, or `nil`: an `http(s)` locator is its
  own link; a sha links to its commit when the repository resolved to a host
  whose commit URL shape is known; a path never links out. Whether a page
  *renders* it is `external_links?/0`'s answer — readers go through
  `with_hrefs/1`.
  """
  @spec external_url(%{
          locator_kind: String.t(),
          locator: String.t(),
          repository: String.t() | nil
        }) :: String.t() | nil
  def external_url(%{locator_kind: "url", locator: "https://" <> _rest = url}), do: url
  def external_url(%{locator_kind: "url", locator: "http://" <> _rest = url}), do: url

  def external_url(%{locator_kind: "sha", locator: sha, repository: "github.com/" <> _ = repo}),
    do: "https://#{repo}/commit/#{sha}"

  def external_url(%{locator_kind: "sha", locator: sha, repository: "gitlab.com/" <> _ = repo}),
    do: "https://#{repo}/-/commit/#{sha}"

  def external_url(_output), do: nil
end
