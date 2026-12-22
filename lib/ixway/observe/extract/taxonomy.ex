defmodule Ixway.Observe.Extract.Taxonomy do
  @moduledoc """
  The labeling vocabulary as versioned data (ADR-0030): two closed
  axes — **activity** (what kind of action the turn is) × **domain** (what
  the work is about) — the closed work-product kinds, and the keyword
  normalization rules the changesets enforce.

  The taxonomy is a unit of measurement, exactly as ADR-0023 made the
  embedding model one: every insight row stores `version/0`, and any edit to
  the lists below is a **new version** — rows labeled under an old version
  become detectably stale, never silently mixed into a rollup. The test
  suite pins a fingerprint of the rendered lists to the version string, so
  editing a list without bumping the version is a red suite, not drift.

  Open-list discipline throughout: `other` is the model's honest "none of
  these fit" and is offered in the prompt with a definition; `unknown` is
  ours — the degradation target for anything unparseable — and is never
  offered. Keywords are open vocabulary under hard normalization; violations
  are dropped, never the row rejected: the prompt asks for the format, this
  module guarantees it.

  Work-product kinds carry an `:evidence` posture. `:hard` kinds require a
  deterministic detector hit or a confirmed candidate — the LLM may title a
  commit, never invent one. `:soft` kinds only the model can see. `:both`
  (`document`, `other`) can arrive either way.

  ## Version history

  Each step is recorded here, with what changed and why; rows labeled under
  an earlier version are reported and swept as a class (ADR-0035), never
  re-labeled to catch up.

  * `ixway.taxonomy.v1` — the original vocabulary (ADR-0030).
  * `ixway.taxonomy.v2` (2026-08-28, ADR-0067) —
    `pull_request` joins the work-product kinds as a hard kind: a `gh pr
    create` whose result carries the PR URL is a detector candidate, so
    the labeler can title a pull request and link it to its durable output
    (`work_products.output_id`) without ever minting a locator. Activities
    and domains are unchanged.
  """

  @version "ixway.taxonomy.v2"

  # The session axes version independently of the turn axes (ADR-0034). They
  # were added after 3,125 turn labels existed, and bumping `@version` for a
  # list those rows never used would have marked every one of them stale for
  # no change to what they measured.
  @session_version "ixway.session-taxonomy.v1"

  @typedoc "One prompt entry of a closed axis: its name and one-line definition."
  @type entry :: %{name: String.t(), definition: String.t()}

  @typedoc "One work-product kind: name, definition, and evidence posture."
  @type kind_entry :: %{
          name: String.t(),
          definition: String.t(),
          evidence: :hard | :soft | :both
        }

  @activities [
    {"implement", "create or extend functionality or structure toward a stated goal"},
    {"fix", "correct a known defect or failure"},
    {"diagnose", "investigate a failure or anomaly to find its cause"},
    {"refactor", "restructure existing work without changing its behavior"},
    {"explore", "orient in an unfamiliar system, codebase, or dataset"},
    {"research", "gather and synthesize external information"},
    {"review", "evaluate existing work and render judgment or feedback"},
    {"test", "write or run verification of behavior"},
    {"configure", "set up or adjust tooling, environments, or settings"},
    {"operate", "run, deploy, monitor, or administer live systems"},
    {"generate", "produce net-new content artifacts (prose, images, copy, decks)"},
    {"transform", "convert or reshape existing data or content between forms"},
    {"analyze", "derive insight or conclusions from data in hand"},
    {"plan", "design, architect, or break down future work"},
    {"communicate", "compose messages intended for humans (mail, posts, replies)"},
    {"delegate", "spawn or coordinate other agents to carry out work"},
    {"converse", "answer questions, discuss, advise — no artifact intended"},
    {"other", "none of the listed activities fits"}
  ]

  @domains [
    {"software", "application code, libraries, APIs"},
    {"infrastructure", "servers, cloud, networking, CI/CD, deployment"},
    {"data", "databases, datasets, pipelines, analytics substrate"},
    {"documents", "prose documents, reports, specs, wikis"},
    {"design", "UI/UX, visual and interaction design"},
    {"security", "vulnerabilities, auth, secrets, compliance-as-security"},
    {"content", "marketing copy, social posts, media, publishing"},
    {"communications", "email, chat, scheduling, meetings"},
    {"finance", "budgets, invoices, accounting, procurement"},
    {"legal", "contracts, policy, regulatory"},
    {"people", "HR, hiring, org matters"},
    {"support", "customer/user support and success"},
    {"sales", "pipeline, outreach, CRM"},
    {"science", "scientific/academic research subject matter"},
    {"education", "teaching, learning materials, training"},
    {"personal", "personal productivity and life admin"},
    {"other", "none of the listed domains fits"}
  ]

  @work_product_kinds [
    {"commit", :hard, "a version-control commit recorded"},
    {"pull_request", :hard, "a pull or merge request opened for review"},
    {"code_change", :hard, "source files created or edited"},
    {"document", :both, "a prose document produced or substantially revised"},
    {"config_change", :hard, "configuration or settings changed"},
    {"deployment", :hard, "software released or deployed to an environment"},
    {"test_run", :hard, "a test suite executed with a parseable outcome"},
    {"artifact", :hard, "a file, page, or release published or exported"},
    {"data_change", :hard, "data or schema written — migrations, records, datasets"},
    {"message_sent", :hard, "a message sent to humans — mail, chat, post"},
    {"analysis", :soft, "conclusions delivered from data examined in the turn"},
    {"answer", :soft, "substantive final text resolving the user's question"},
    {"decision", :soft, "an explicit choice recorded with rationale"},
    {"plan", :soft, "a produced plan or design the user received"},
    {"review", :soft, "a delivered evaluation of existing work"},
    {"other", :both, "a work product none of the listed kinds fits"}
  ]

  # What *shape* a session's work took — structural, never evaluative. Drift
  # lives here and not in `@outcomes` on purpose: a session that wandered is
  # a fact about its arc, and filing it as an outcome would make "wandered"
  # read as "failed".
  @archetypes [
    {"one_shot", "a single exchange; the answer was the whole session"},
    {"focused_task", "one stated goal, pursued to a stated end"},
    {"build_out", "sustained implementation across many turns"},
    {"debug_loop", "repeated diagnose, change, verify cycles"},
    {"exploration", "orienting in unfamiliar territory with no single goal"},
    {"research_dig", "sustained gathering of external information"},
    {"review_pass", "evaluating work that already existed"},
    {"pipeline_run", "mechanical repetition of one task shape"},
    {"ops_session", "running, monitoring or administering live systems"},
    {"drifted", "began on one goal and ended somewhere unrelated"},
    {"other", "a session shape none of the listed ones fits"}
  ]

  # How the work ended. `delivered` is evidence-gated in the changeset — the
  # model may say it, and only a detector-proven work product lets it stand
  # (ADR-0034). Without one it degrades to `partial`, never to a rejected row.
  @outcomes [
    {"delivered", "the goal was reached and something was produced"},
    {"answered", "a question was resolved; no artifact was intended"},
    {"partial", "real progress, but the goal was not reached"},
    {"blocked", "an obstacle stopped the work, and the session shows it"},
    {"inconclusive", "no discernible resolution either way"}
  ]

  @activity_names Enum.map(@activities, &elem(&1, 0)) ++ ["unknown"]
  @archetype_names Enum.map(@archetypes, &elem(&1, 0)) ++ ["unknown"]
  @outcome_names Enum.map(@outcomes, &elem(&1, 0)) ++ ["unknown"]
  @domain_names Enum.map(@domains, &elem(&1, 0)) ++ ["unknown"]
  @kind_names Enum.map(@work_product_kinds, &elem(&1, 0))
  @hard_kinds for {name, :hard, _definition} <- @work_product_kinds, do: name

  @max_keywords 5
  @max_keyword_length 32
  @keyword_shape ~r/^[a-z0-9]+(-[a-z0-9]+){0,2}$/

  @doc "The taxonomy version every insight row stores. Any list edit bumps it."
  @spec version() :: String.t()
  def version, do: @version

  @doc "The activity axis as prompt entries, `other` included, `unknown` never."
  @spec activities() :: [entry()]
  def activities,
    do: Enum.map(@activities, fn {name, definition} -> %{name: name, definition: definition} end)

  @doc "The domain axis as prompt entries, `other` included, `unknown` never."
  @spec domains() :: [entry()]
  def domains,
    do: Enum.map(@domains, fn {name, definition} -> %{name: name, definition: definition} end)

  @doc "The session-axis version every session insight row stores."
  @spec session_version() :: String.t()
  def session_version, do: @session_version

  @doc "The archetype axis as prompt entries, `other` included, `unknown` never."
  @spec archetypes() :: [entry()]
  def archetypes,
    do: Enum.map(@archetypes, fn {name, definition} -> %{name: name, definition: definition} end)

  @doc "The outcome axis as prompt entries. No `other`: the five cover the space."
  @spec outcomes() :: [entry()]
  def outcomes,
    do: Enum.map(@outcomes, fn {name, definition} -> %{name: name, definition: definition} end)

  @doc "Every storable archetype value: the prompt entries plus `unknown`."
  @spec archetype_names() :: [String.t()]
  def archetype_names, do: @archetype_names

  @doc "Every storable outcome value: the prompt entries plus `unknown`."
  @spec outcome_names() :: [String.t()]
  def outcome_names, do: @outcome_names

  @doc "Degrades a raw archetype label to a listed name or `\"unknown\"`."
  @spec normalize_archetype(raw :: term()) :: String.t()
  def normalize_archetype(raw), do: normalize_label(raw, @archetype_names)

  @doc "Degrades a raw outcome label to a listed name or `\"unknown\"`."
  @spec normalize_outcome(raw :: term()) :: String.t()
  def normalize_outcome(raw), do: normalize_label(raw, @outcome_names)

  @doc "The closed work-product kinds with their evidence posture."
  @spec work_product_kinds() :: [kind_entry()]
  def work_product_kinds do
    Enum.map(@work_product_kinds, fn {name, evidence, definition} ->
      %{name: name, definition: definition, evidence: evidence}
    end)
  end

  @doc "Every storable activity value: the prompt entries plus `unknown`."
  @spec activity_names() :: [String.t()]
  def activity_names, do: @activity_names

  @doc "Every storable domain value: the prompt entries plus `unknown`."
  @spec domain_names() :: [String.t()]
  def domain_names, do: @domain_names

  @doc "Every storable work-product kind."
  @spec kind_names() :: [String.t()]
  def kind_names, do: @kind_names

  @doc """
  Whether a kind requires hard evidence — a deterministic detector hit or a
  confirmed candidate. The LLM may never invent a row of a hard kind.
  """
  @spec hard_kind?(kind :: String.t()) :: boolean()
  def hard_kind?(kind), do: kind in @hard_kinds

  @doc "Degrades a raw activity label to a listed name or `\"unknown\"`."
  @spec normalize_activity(raw :: term()) :: String.t()
  def normalize_activity(raw), do: normalize_label(raw, @activity_names)

  @doc "Degrades a raw domain label to a listed name or `\"unknown\"`."
  @spec normalize_domain(raw :: term()) :: String.t()
  def normalize_domain(raw), do: normalize_label(raw, @domain_names)

  defp normalize_label(raw, names) when is_binary(raw) do
    candidate = raw |> String.trim() |> String.downcase()
    if candidate in names, do: candidate, else: "unknown"
  end

  defp normalize_label(_raw, _names), do: "unknown"

  @doc """
  Normalizes an LLM-proposed keyword batch: lowercase `[a-z0-9-]`,
  hyphen-joined, 1–3 words, ≤#{@max_keyword_length} chars each, deduplicated,
  first #{@max_keywords} kept. Repairs what it can (case, whitespace,
  underscores); drops what it can't — violations cost the keyword, never the
  row.
  """
  @spec normalize_keywords(raw :: term()) :: [String.t()]
  def normalize_keywords(raw) when is_list(raw) do
    raw
    |> Enum.filter(&is_binary/1)
    |> Enum.flat_map(&normalize_keyword/1)
    |> Enum.uniq()
    |> Enum.take(@max_keywords)
  end

  def normalize_keywords(_raw), do: []

  defp normalize_keyword(raw) do
    candidate =
      raw
      |> String.downcase()
      |> String.replace(~r/[\s_-]+/, "-")
      |> String.trim("-")

    if byte_size(candidate) <= @max_keyword_length and candidate =~ @keyword_shape do
      [candidate]
    else
      []
    end
  end
end
