defmodule Ixway.Observe.Extract.SessionDigest do
  @moduledoc """
  The L0 digest one grain up: what a session *contains*, rendered as stable
  bytes so its hash can be a memo key (ADR-0034).

  `Digest`'s iron constraint carries over verbatim — **no row ids, no
  timestamps, no unordered-map iteration** — plus one this grain needs:

  > **No wall-clock durations either.**

  Duration is not content identity. Two byte-identical sessions run a week
  apart must hash the same, or the label/anchor split pays nothing. Duration
  is real and useful, and it is read deterministically *beside* the label.

  Ordering is wall clock, not `seq`: `seq` is the message index within an
  agent's thread, so a session with subagents interleaves lanes and the
  "ordered path" is not ordered. Order is part of the key rather than a set,
  because a session that explored-then-implemented is not the session that
  implemented-then-explored, and a set hash calls them identical.

  Both taxonomy versions are in the bytes, so a re-label of either axis set
  invalidates session digests rather than leaving them silently stale.

  ## Work projects are scoped facts

  The leading work-context section resolves directories against what the
  session's authorization project already knows (`WorkContext.Known`), so a
  worktree reads as its repository. A session with no work-context evidence
  instead leads with that project's known-project list, which the label
  chooses from. Both are in the bytes: the memo then never carries one
  project's repositories into a byte-identical session elsewhere, and a
  session labeled before its project list changed is honestly stale.

  ## What it reads, and the one exception

  Everything is a distillation — turn summaries, axes, keywords, detector
  counts — so the digest works identically under every retention tier. The
  exception is `## opening`, a bounded prefix of the first turn's real user
  text, because purpose is most legible from what was *asked* and a 12-word
  summary of turn 1 systematically loses the goal. Where content is no longer
  retained it renders `(opening text not retained)`, and because those bytes
  are in the digest, a session digested before and after a sweep hashes
  differently and re-labels. That is correct, not drift.

  ## Truncation is stated in the bytes

  A session longer than the path cap renders its head and tail plus an
  **exact** histogram of the elided middle, with a catch-all line so the
  counts conserve. The model never has to guess how
  much it was not shown, and the memo key covers the truncation.
  """

  import Ecto.Query

  alias Ixway.Observe.{Agent, RequestRecord, ToolCall}

  alias Ixway.Observe.Extract.{
    Digest,
    Eligibility,
    HarnessPrompt,
    Insights,
    Taxonomy,
    WorkContext
  }

  alias Ixway.Observe.Extract.WorkContext.Known
  alias Ixway.Repo

  # v2 includes the union of turn work contexts, before path truncation.
  # v3 resolves them against the authorization project's known repositories,
  # leads an evidence-free session with its known projects, and asks for one
  # project plus topics; the hourly rekey re-derives v2 labels.
  @version "ixway.session-digest.v3"

  # The path cap. Head + tail, with the middle rendered as an exact mix.
  @path_lines 60
  @head_lines 25
  @tail_lines 25
  @opening_chars 400
  @mix_lines 12
  @title_chars 80
  @opening_scan_blocks 8

  @typedoc "Everything the session digest renders, already loaded."
  @type session :: %{
          optional(:work_context) => map(),
          optional(:known_projects) => [map()],
          turns: [map()],
          shape: map(),
          opening: String.t() | nil,
          products: [map()],
          coverage: map(),
          hard_products: non_neg_integer()
        }

  @doc "The digest version every session insight row stores."
  @spec version() :: String.t()
  def version, do: @version

  @doc "The memo key: sha256 over the rendered bytes, as at turn grain."
  @spec hash(digest :: String.t()) :: binary()
  def hash(digest), do: :crypto.hash(:sha256, digest)

  @doc """
  Loads one session's digest inputs.

  `{:error, :not_labelable}` when no turn of the session carries a label —
  there is nothing to summarize but the shape, and a purpose inferred from no
  content would be invention.
  """
  @spec load_session(session_id :: Ecto.UUID.t()) ::
          {:ok, session()} | {:error, :not_found | :not_labelable}
  def load_session(session_id) do
    path = Insights.session_path(session_id)

    cond do
      path.turns == [] -> {:error, :not_found}
      path.coverage.labeled == 0 -> {:error, :not_labelable}
      true -> {:ok, build_session(session_id, path)}
    end
  end

  defp build_session(session_id, path) do
    known = Known.for_session(session_id)

    contexts =
      path.turns
      |> Enum.map(&Map.get(&1, :work_context, %{}))
      |> WorkContext.merge()
      |> Map.fetch!("contexts")
      |> Known.resolve(known)

    %{
      work_context: WorkContext.normalize(%{"contexts" => contexts}),
      known_projects: if(contexts == [], do: known.projects, else: []),
      turns: path.turns,
      shape: shape(session_id, path),
      opening: opening_text(path.turns),
      products: path.products,
      coverage: path.coverage,
      hard_products: Enum.count(path.products, &(&1.source in ~w(deterministic confirmed)))
    }
  end

  @doc """
  Renders the digest. Deterministic for a given session's content — same
  content, same bytes, same hash, on any machine at any time.
  """
  @spec build(session :: session()) :: String.t()
  def build(session) do
    IO.iodata_to_binary([
      WorkContext.render(Map.get(session, :work_context, %{})),
      WorkContext.render_known(Map.get(session, :known_projects, [])),
      @version,
      "\ntaxonomy ",
      Taxonomy.version(),
      " ",
      Taxonomy.session_version(),
      "\n\n## shape\n",
      shape_section(session.shape, session.coverage),
      "\n\n## opening\n",
      session.opening || "(opening text not retained)",
      "\n\n## path\n",
      observed_note(session.turns),
      path_section(session.turns),
      "\n\n## products\n",
      products_section(session.products),
      "\n"
    ])
  end

  defp observed_note(turns) do
    case Enum.count(turns, &Map.get(&1, :provisional?, false)) do
      0 ->
        ""

      count ->
        "#{count} turn label(s) describe observed work only, not completed turns; " <>
          "this includes any such turns elided below.\n"
    end
  end

  @doc "Render classifier evidence without turn categories, keywords or soft product claims."
  @spec decision_state(session :: session()) :: String.t()
  def decision_state(data) do
    build(%{
      data
      | turns:
          Enum.map(
            data.turns,
            &Map.merge(&1, %{activity: "withheld", domain: "withheld", keywords: []})
          ),
        products: Enum.filter(data.products, &(&1.source in ~w(deterministic confirmed)))
    })
  end

  @doc "How many path lines `build/1` will render for these turns."
  @spec turns_seen(turns :: [map()]) :: non_neg_integer()
  def turns_seen(turns) when length(turns) <= @path_lines, do: length(turns)
  def turns_seen(_turns), do: @head_lines + @tail_lines

  @doc "Whether `build/1` elides any of these turns."
  @spec truncated?(turns :: [map()]) :: boolean()
  def truncated?(turns), do: length(turns) > @path_lines

  # -- sections --------------------------------------------------------------

  defp shape_section(shape, coverage) do
    [
      "turns #{coverage.turns} (#{coverage.labeled} labeled, #{coverage.turns - coverage.labeled} unlabeled)",
      "agents #{shape.agents} (#{shape.main} main, #{shape.subagents} subagent#{auxiliary_shape(shape)})",
      "requests #{shape.requests}; deepest turn #{shape.deepest} requests",
      "tools " <> tool_line(shape.tools, shape.errors),
      "models " <> model_line(shape.models)
    ]
    |> Enum.join("\n")
  end

  defp auxiliary_shape(shape) do
    for class <- [:utility, :compaction], Map.get(shape, class, 0) > 0, into: "" do
      ", #{shape[class]} #{class} analysis"
    end
  end

  defp tool_line([], _errors), do: "(none)"

  defp tool_line(tools, errors) do
    named = Enum.map_join(tools, " ", fn {name, count} -> "#{name} x#{count}" end)
    if errors > 0, do: "#{named} (#{errors} errored)", else: named
  end

  defp model_line([]), do: "(none)"
  defp model_line(models), do: Enum.map_join(models, ", ", fn {id, n} -> "#{id} x#{n}" end)

  # The path, in wall-clock order. Over the cap it renders head, an exact mix
  # of the elided middle, then tail — the counts conserve, so the model knows
  # precisely what it was not shown.
  defp path_section(turns) when length(turns) <= @path_lines do
    turns |> Enum.with_index(1) |> Enum.map_join("\n", &path_line/1)
  end

  defp path_section(turns) do
    total = length(turns)
    head = Enum.take(turns, @head_lines)
    tail = Enum.take(turns, -@tail_lines)
    elided = turns |> Enum.slice(@head_lines, total - @head_lines - @tail_lines)

    [
      "(turns #{@head_lines + 1}-#{total - @tail_lines} elided; the mix below is exact)",
      head |> Enum.with_index(1) |> Enum.map_join("\n", &path_line/1),
      "[#{length(elided)} turns elided]",
      elided_mix(elided),
      tail
      |> Enum.with_index(total - @tail_lines + 1)
      |> Enum.map_join("\n", &path_line/1)
    ]
    |> Enum.join("\n")
  end

  defp path_line({%{labeled?: false}, index}), do: "#{index}. unlabeled"

  defp path_line({turn, index}) do
    keywords = if turn.keywords == [], do: "", else: " [#{Enum.join(turn.keywords, ", ")}]"

    observed =
      if Map.get(turn, :provisional?, false), do: " (observed so far; incomplete turn)", else: ""

    ~s(#{index}. #{turn.activity}/#{turn.domain} "#{turn.summary}"#{keywords}#{observed})
  end

  # Exact, with a catch-all so every elided turn is counted somewhere — the
  # conservation discipline `Composition`'s `other` bucket holds.
  defp elided_mix(turns) do
    groups =
      turns
      |> Enum.group_by(&{&1.activity, &1.domain})
      |> Enum.map(fn {{activity, domain}, rows} -> {activity, domain, length(rows)} end)
      |> Enum.sort_by(fn {activity, domain, count} -> {-count, activity || "", domain || ""} end)

    {shown, rest} = Enum.split(groups, @mix_lines)

    lines =
      Enum.map(shown, fn {activity, domain, count} ->
        "#{activity || "unlabeled"}/#{domain || "-"} x#{count}"
      end)

    case rest do
      [] ->
        Enum.join(lines, "\n")

      _more ->
        remainder = rest |> Enum.map(fn {_a, _d, count} -> count end) |> Enum.sum()

        Enum.join(
          lines ++ ["[#{length(rest)} further activity x domain pairs, #{remainder} turns]"],
          "\n"
        )
    end
  end

  defp products_section([]), do: "(none)"

  defp products_section(products) do
    products
    |> Enum.group_by(&{&1.kind, &1.source})
    |> Enum.sort_by(fn {{kind, source}, rows} -> {-length(rows), kind, source} end)
    |> Enum.map_join("\n", fn {{kind, source}, rows} ->
      titles =
        rows
        |> Enum.map(& &1.title)
        |> Enum.reject(&is_nil/1)
        |> Enum.take(3)
        |> Enum.map_join("; ", &(&1 |> String.slice(0, @title_chars) |> String.trim()))

      base = "#{kind} x#{length(rows)} #{source}"
      if titles == "", do: base, else: ~s(#{base}: "#{titles}")
    end)
  end

  # -- shape -----------------------------------------------------------------

  # Every count here filters excluded classes through `Eligibility`'s own
  # list. `gateway_requests` is class-blind, and so are
  # `sessions.request_count` and `sessions.tree_total_tokens` — using those
  # stored counters would fold the labeler's own traffic into the shape it is
  # being shown (ADR-0034's loop hole).
  # The session's requests that carry a thread: accreted onto one of its
  # agents, with at least one message (ADR-0144's `thread_len`).
  defp threaded_requests(session_id, excluded) do
    from r in RequestRecord,
      where: r.derived_session_id == ^session_id,
      where: r.request_class not in ^excluded,
      where:
        r.thread_len > 0 or
          r.id in subquery(
            from l in Ixway.Observe.Extract.LabeledRequest, select: l.gateway_request_id
          )
  end

  defp shape(session_id, path) do
    # The narrow list, not the eligibility one: a harness utility call is
    # part of what this conversation did and belongs in its shape, while the
    # labeler's own traffic must never appear in what the labeler is shown.
    excluded = Eligibility.self_traffic_classes()

    agents =
      Repo.all(
        from a in Agent,
          where: type(a.session_id, Ecto.UUID) == ^session_id,
          select: a.kind
      )

    threaded = threaded_requests(session_id, excluded)
    requests = Repo.one(from r in threaded, select: count(r.id, :distinct))

    models =
      Repo.all(
        from r in threaded,
          where: not is_nil(r.resolved_model),
          group_by: r.resolved_model,
          order_by: [desc: count(r.id, :distinct), asc: r.resolved_model],
          select: {r.resolved_model, count(r.id, :distinct)}
      )

    tools =
      Repo.all(
        from t in ToolCall,
          where: type(t.session_id, Ecto.UUID) == ^session_id,
          group_by: t.tool_name,
          order_by: [desc: count(t.id), asc: t.tool_name],
          select: {t.tool_name, count(t.id)}
      )

    errors =
      Repo.one(
        from t in ToolCall,
          where: type(t.session_id, Ecto.UUID) == ^session_id and t.is_error,
          select: count(t.id)
      )

    %{
      agents: length(agents),
      main: Enum.count(agents, &(&1 == "main")),
      subagents: Enum.count(agents, &(&1 == "subagent")),
      utility: Enum.count(path.turns, &(&1.agent_kind == "utility")),
      compaction: Enum.count(path.turns, &(&1.agent_kind == "compaction")),
      requests: requests || 0,
      deepest: path.turns |> Enum.map(&(&1.requests || 0)) |> Enum.max(fn -> 0 end),
      tools: tools,
      errors: errors || 0,
      models: models
    }
  end

  # The first labeled turn's real opening text — the one place this digest
  # reads content rather than a distillation, and the reason is that a
  # 12-word summary of turn 1 loses the goal the session was chasing.
  defp opening_text([]), do: nil

  defp opening_text(turns) do
    turn = Enum.find(turns, & &1.labeled?) || hd(turns)
    opening_message_text(turn.turn_id)
  end

  defp opening_message_text(nil), do: nil

  defp opening_message_text(turn_id) do
    Repo.all(
      from mb in Ixway.Observe.MessageBlock,
        join: c in Ixway.Observe.ContentBlock,
        on: c.hash == mb.block_hash,
        where:
          mb.message_id == type(^turn_id, Ecto.UUID) and c.block_type == "text" and
            not is_nil(c.content),
        order_by: [asc: mb.position],
        limit: @opening_scan_blocks,
        select: fragment("substring(? from 1 for 4096)", c.content)
    )
    |> Enum.map(&Insights.extract_text_prefix/1)
    |> Enum.reject(&(is_nil(&1) or Digest.reminder_text?(&1) or HarnessPrompt.harness?(&1)))
    |> List.first()
    |> trim_opening()
  end

  # The first *non-reminder* text block, the same rule the recurrence key
  # applies. Without it a harness injection becomes the session's stated
  # opening — on real traffic, a `<system-reminder>` dump of CLAUDE.md
  # rather than the question the user actually asked.
  defp trim_opening(nil), do: nil
  defp trim_opening(text), do: text |> String.slice(0, @opening_chars) |> String.trim()
end
