defmodule Ixway.Observe.Outputs.Audit do
  @moduledoc """
  The outputs invariants for `mix ixway.audit` (ADR-0067, ADR-0015),
  checked against whatever tool calls and outputs the database holds
  rather than against a fixture.

  Six checks:

  * **PR coverage** — every successful `gh pr create` whose result is in
    hand has a `pull_request` output. A miss is a defect: the result *is*
    the URL.
  * **commit coverage** — every successful `git commit` whose result is in
    hand has a `commit` output. A miss is a defect; a commit that has one
    anchored only to its command (a `-q` whose result carried no sha) is
    coverage rather than defect, and is counted as a note.
    Both coverage checks report unreadable retained tool-use blocks as
    unverifiable evidence.
  * **exact locators** — no `exact`-confidence locator is absent from the
    producing call's result. Verifiable only while that result's bytes are
    retained; after `forget_content` the check says *unverifiable* in a
    note, never *wrong*.
  * **work-product agreement** — per turn, the label's hard kinds and the
    outputs' kinds agree on the kinds both vocabularies name: `commit`, and
    `code_change`/`config_change` against `file`. Kinds only one side names
    (`test_run`, `deployment`'s two different command lists) are excluded,
    and so are file outputs a shell redirect produced, which no detector
    reads.

  * **links** — every `work_products.output_id` points at an output with an
    `output_attributions` row in the product's own session
    (`Ixway.Observe.Outputs.Link`). Not `outputs.session_id`: a `file`
    output is one row per path across sessions (ADR-0067's uniqueness),
    first minted wherever the path was first written, so a later session's
    product legitimately links to a row another session owns — what makes
    the link its own is the attribution in its session. A product whose
    turn was nilified by a re-derive cannot be placed and is counted as
    unverifiable, never flagged.
  * **PR products** — a `pull_request` work product (taxonomy v2) is linked
    to a `pull_request` output: the kind exists only as a detector candidate
    read off the producer's own result, so the output it names was minted
    from the same bytes and the link is expected, not optional.

  Every check scopes by `since` on the tool call's `inserted_at`, as the
  tool-call pairing check does; the two link checks scope on the work
  product's.
  """

  import Ecto.Query

  alias Ixway.Observe.{
    Agent,
    ContentBlock,
    Message,
    Output,
    OutputAttribution,
    ToolCall,
    ToolShape
  }

  alias Ixway.Observe.Extract.WorkProduct
  alias Ixway.Repo

  @git_commit "\\mgit(\\s+-\\S+)*\\s+commit\\M"
  @gh_pr_create "\\mgh pr create\\M"

  @typedoc "A finding, a note, or evidence the check cannot verify."
  @type result :: String.t() | {:note, String.t()} | {:unverifiable, String.t()}

  @doc "Every successful `gh pr create` with a result in hand has a `pull_request` output."
  @spec pull_request_findings(since :: DateTime.t() | nil) :: [result()]
  def pull_request_findings(since) do
    since
    |> coverage_findings(@gh_pr_create, "pull_request", fn tool_use_id, session_id ->
      "tool call #{tool_use_id} (session #{session_id}) ran gh pr create with a result " <>
        "but has no pull_request output"
    end)
  end

  @doc """
  Every successful `git commit` with a result in hand has a `commit` output;
  the ones anchored only to their command are counted, not flagged.
  """
  @spec commit_findings(since :: DateTime.t() | nil) :: [result()]
  def commit_findings(since) do
    missing =
      since
      |> coverage_findings(@git_commit, "commit", fn tool_use_id, session_id ->
        "tool call #{tool_use_id} (session #{session_id}) ran git commit with a result " <>
          "but has no commit output"
      end)

    command_only =
      Repo.one(
        from(o in since_outputs(since),
          where: o.kind == "commit" and o.locator_kind == "command",
          select: count(o.id)
        )
      )

    if command_only == 0 do
      missing
    else
      missing ++
        [
          {:note,
           "#{command_only} commit output(s) carry only a command locator — the result " <>
             "showed no sha; coverage, not defect"}
        ]
    end
  end

  @doc """
  No `exact` locator is absent from its producing result while the result
  is retained; forgotten results make the locator unverifiable, not wrong.
  """
  @spec exact_locator_findings(since :: DateTime.t() | nil) :: [result()]
  def exact_locator_findings(since) do
    rows =
      Repo.all(
        from(o in since_outputs(since),
          join: t in ToolCall,
          on: t.session_id == o.session_id and t.tool_use_id == o.tool_use_id,
          left_join: r in ContentBlock,
          on: r.hash == t.result_block_hash,
          where: o.confidence == "exact",
          select: %{
            id: type(o.id, Ecto.UUID),
            kind: o.kind,
            locator: o.locator,
            result: r.content
          }
        )
      )

    {unverifiable, verifiable} = Enum.split_with(rows, &is_nil(&1.result))

    findings =
      for %{result: result} = row <- verifiable,
          not String.contains?(result, row.locator) do
        "output #{row.id} (#{row.kind}) claims exact locator #{row.locator} " <>
          "absent from the producing result"
      end

    case unverifiable do
      [] ->
        findings

      _some ->
        findings ++
          [
            {:note,
             "#{length(unverifiable)} exact locator(s) unverifiable — the producing " <>
               "result's content is no longer retained"}
          ]
    end
  end

  @doc """
  Per turn, the label's hard kinds and the outputs' kinds agree on the
  kinds both name (`commit`; `code_change`/`config_change` as `file`).

  A turn is its *position* — the boundary message's `(agent_id, seq)` — not
  a message row id. The accretion tree can hold two byte-identical copies
  of one boundary (one deployment's busiest agent carries 14,670 message
  rows), with the label anchored to the older copy and the outputs
  re-pointed to the newer by the latest derive; compared by row id they
  never meet, compared by position they are one turn. A disagreeing turn
  none of whose producing results are retained any more is reported as
  unverifiable, the exact-locator check's posture, never as wrong.
  """
  @spec agreement_findings(since :: DateTime.t() | nil) :: [result()]
  def agreement_findings(since) do
    labeled_rows =
      Repo.all(
        from(wp in WorkProduct,
          join: m in Message,
          on: m.id == wp.turn_id,
          where: wp.kind in ~w(commit code_change config_change),
          where: ^since_message_filter(since),
          select: {type(m.agent_id, Ecto.UUID), m.seq, wp.kind}
        )
      )

    labeled =
      labeled_rows
      |> Enum.group_by(fn {agent_id, seq, _kind} -> {agent_id, seq} end, fn {_a, _s, kind} ->
        mapped_kind(kind)
      end)
      |> Map.new(fn {key, kinds} -> {key, MapSet.new(kinds)} end)

    if labeled == %{} do
      []
    else
      boundaries = boundary_map(labeled)
      boundary_ids = Map.keys(boundaries)
      derived = derived_kinds(boundary_ids, boundaries)
      retained = retained_keys(boundary_ids, boundaries)

      {verifiable, unverifiable} =
        labeled
        |> Enum.sort()
        |> Enum.reject(fn {key, kinds} -> kinds == Map.get(derived, key, MapSet.new()) end)
        |> Enum.split_with(fn {key, _kinds} -> MapSet.member?(retained, key) end)

      findings =
        for {{agent_id, seq}, kinds} <- verifiable do
          "turn #{agent_id}/#{seq}: work products name #{format(kinds)} but outputs name " <>
            "#{format(Map.get(derived, {agent_id, seq}, MapSet.new()))}"
        end

      case unverifiable do
        [] ->
          findings

        _some ->
          findings ++
            [
              {:note,
               "#{length(unverifiable)} labeled turn(s) disagree with outputs but are " <>
                 "unverifiable — their producing results are no longer retained"}
            ]
      end
    end
  end

  # Every boundary message row at a labeled position — including the
  # duplicate accretion copies the label never pointed at — as `id => key`.
  defp boundary_map(labeled) do
    keys = Map.keys(labeled)
    agent_ids = keys |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    seqs = keys |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    Repo.all(
      from(m in Message,
        where: m.agent_id in ^agent_ids and m.seq in ^seqs and m.turn_boundary,
        select: {type(m.id, Ecto.UUID), type(m.agent_id, Ecto.UUID), m.seq}
      )
    )
    |> Enum.filter(fn {_id, agent_id, seq} -> Map.has_key?(labeled, {agent_id, seq}) end)
    |> Map.new(fn {id, agent_id, seq} -> {id, {agent_id, seq}} end)
  end

  defp derived_kinds(boundary_ids, boundaries) do
    # Read at runtime: `ToolShape` calls the dialect readers, so a compile-time
    # read would make this module compile-connected to them.
    file_tools = ToolShape.file_tools()

    Repo.all(
      from(at in OutputAttribution,
        join: o in Output,
        on: o.id == at.output_id,
        join: t in ToolCall,
        on: t.id == at.tool_call_id,
        where: at.turn_id in ^boundary_ids,
        where:
          (o.kind == "commit" and at.role in ~w(produced amended)) or
            (o.kind == "file" and t.tool_name in ^file_tools),
        select: {type(at.turn_id, Ecto.UUID), o.kind}
      )
    )
    |> Enum.group_by(fn {turn_id, _kind} -> Map.fetch!(boundaries, turn_id) end, &elem(&1, 1))
    |> Map.new(fn {key, kinds} -> {key, MapSet.new(kinds)} end)
  end

  # Positions with at least one call whose result is still in hand — the
  # only turns a disagreement can be checked against.
  defp retained_keys(boundary_ids, boundaries) do
    Repo.all(
      from(t in ToolCall,
        join: um in Message,
        on: um.id == t.use_message_id,
        join: r in ContentBlock,
        on: r.hash == t.result_block_hash,
        where: um.turn_id in ^boundary_ids and not is_nil(t.result_message_id),
        where: not is_nil(r.content),
        distinct: true,
        select: type(um.turn_id, Ecto.UUID)
      )
    )
    |> MapSet.new(&Map.fetch!(boundaries, &1))
  end

  # Match command fields across tool names so a new shell harness with no
  # output parser still surfaces as missing coverage. Keep malformed evidence
  # visible without reading retained command bytes into the report.
  defp coverage_findings(since, pattern, kind, describe) do
    rows =
      Repo.all(
        from(t in since_calls(since),
          join: u in ContentBlock,
          on: u.hash == t.use_block_hash,
          join: r in ContentBlock,
          on: r.hash == t.result_block_hash,
          inner_lateral_join:
            command in fragment(
              "public.ixway_audit_tool_command_matches(?, ?)",
              u.content,
              ^pattern
            ),
          on: true,
          left_join: at in OutputAttribution,
          on: at.session_id == t.session_id and at.tool_use_id == t.tool_use_id,
          left_join: o in Output,
          on: o.id == at.output_id and o.kind == ^kind,
          where: t.is_error == false,
          where: not is_nil(u.content) and not is_nil(r.content),
          where: command.matches == true or is_nil(command.matches),
          group_by: [t.tool_use_id, t.session_id, command.matches],
          having: is_nil(command.matches) or count(o.id) == 0,
          select: {t.tool_use_id, type(t.session_id, Ecto.UUID), command.matches}
        )
      )

    {unreadable, missing} = Enum.split_with(rows, &is_nil(elem(&1, 2)))

    findings =
      for {tool_use_id, session_id, true} <- missing, do: describe.(tool_use_id, session_id)

    case unreadable do
      [] ->
        findings

      _ ->
        findings ++
          [
            {:unverifiable,
             "#{length(unreadable)} retained tool-use block(s) could not be decoded for command coverage"}
          ]
    end
  end

  @doc "Every linked work product points at an output attributed in its own session."
  @spec link_findings(since :: DateTime.t() | nil) :: [result()]
  def link_findings(since) do
    rows =
      Repo.all(
        from(wp in since_products(since),
          join: o in Output,
          as: :output,
          on: o.id == wp.output_id,
          left_join: m in Message,
          on: m.id == wp.turn_id,
          left_join: a in Agent,
          as: :agent,
          on: a.id == m.agent_id,
          select: %{
            id: type(wp.id, Ecto.UUID),
            kind: wp.kind,
            output_id: type(o.id, Ecto.UUID),
            attributed:
              exists(
                from(at in OutputAttribution,
                  where: at.output_id == parent_as(:output).id,
                  where: at.session_id == parent_as(:agent).session_id,
                  select: 1
                )
              ),
            session_id: type(a.session_id, Ecto.UUID)
          }
        )
      )

    {unverifiable, placed} = Enum.split_with(rows, &is_nil(&1.session_id))

    findings =
      for row <- placed, not row.attributed do
        "work product #{row.id} (#{row.kind}) links to output #{row.output_id} with no " <>
          "attribution in the product's session"
      end

    case unverifiable do
      [] ->
        findings

      _some ->
        findings ++
          [
            {:note,
             "#{length(unverifiable)} linked work product(s) unverifiable — their turn was " <>
               "nilified by a re-derive, so the session cannot be placed"}
          ]
    end
  end

  @doc "Every `pull_request` work product is linked to a `pull_request` output."
  @spec pull_request_product_findings(since :: DateTime.t() | nil) :: [result()]
  def pull_request_product_findings(since) do
    Repo.all(
      from(wp in since_products(since),
        left_join: o in Output,
        on: o.id == wp.output_id,
        where: wp.kind == "pull_request",
        where: is_nil(o.id) or o.kind != "pull_request",
        select: {type(wp.id, Ecto.UUID), o.kind}
      )
    )
    |> Enum.map(fn
      {id, nil} -> "pull_request work product #{id} is linked to no output"
      {id, kind} -> "pull_request work product #{id} is linked to a #{kind} output"
    end)
  end

  defp mapped_kind("commit"), do: "commit"
  defp mapped_kind(_code_or_config_change), do: "file"

  defp format(kinds), do: kinds |> Enum.sort() |> inspect()

  defp since_calls(nil), do: ToolCall
  defp since_calls(since), do: from(t in ToolCall, where: t.inserted_at >= ^since)

  defp since_outputs(nil), do: Output
  defp since_outputs(since), do: from(o in Output, where: o.inserted_at >= ^since)

  defp since_products(nil), do: WorkProduct
  defp since_products(since), do: from(wp in WorkProduct, where: wp.inserted_at >= ^since)

  # The message binding is the second in the join, so a scoped filter names
  # it; `true` when unscoped, as the tool-call pairing check does.
  defp since_message_filter(nil), do: true
  defp since_message_filter(since), do: dynamic([_wp, m], m.inserted_at >= ^since)
end
