defmodule Ixway.Observe.Extract.Prompt do
  @moduledoc """
  The labeling prompt and the tolerant label parse, shared by every HTTP
  backend client.

  `instructions/0` is a pure function of `Taxonomy` — the offered names and
  their one-line definitions come from the versioned lists, `other` included
  and `unknown` never offered (it is ours, the degradation target). The
  digest itself rides as the user message; these instructions are the system
  side, identical across dialects so two backends labeling the same digest
  differ only in the model that answered.

  `parse/1` is forgiving about transport — models fence JSON and wrap it in
  prose — and strict about shape: a decodable JSON *object* or
  `{:error, :unparseable_label}`. Value normalization (category degradation,
  keyword rules, work-product reconciliation) stays where it lives, in the
  changesets and the Labeler; the parser never repairs content.
  """

  alias Ixway.Observe.Extract.Taxonomy

  @doc "The system instructions, built from the versioned taxonomy."
  @spec instructions() :: String.t()
  def instructions do
    """
    You label one agent turn from its digest. Reply with a single JSON \
    object and nothing else:

    {"summary": "...", "activity": "...", "domain": "...", \
    "topics": ["..."], "keywords": ["..."], "work_products": [{"kind": "...", "title": "...", \
    "detail": "..."}]}

    summary: what the turn accomplished, 12 words or fewer.
    A "## harness" section means the coding tool, not a person, wrote that
    request (a status line, a compaction, a recap); say what the tool asked
    for and do not describe it as the user's task.

    activity — exactly one name from this list:
    #{entries(Taxonomy.activities())}

    domain — exactly one name from this list:
    #{entries(Taxonomy.domains())}

    topics: up to 5 named subjects the turn's work concerned — products, \
    companies, codebases, files or documents — each named as the digest names \
    it. Empty for generic work. A leading "## work context" section is where \
    the work happened; it is not a topic unless the work discussed it.

    keywords: up to 5, each 1-3 lowercase words joined by hyphens.

    work_products — the digest's "## products" section lists detected \
    candidates: confirm each real one by repeating its kind and giving it a \
    title. You may add kinds only your reading can see (answer, analysis, \
    decision, plan, review). Never invent a product the candidates do not \
    show — a commit, pull request, deployment, or file change without a \
    candidate must not appear. For a document, add "path": the written \
    file that is the document, exactly as the digest names it, or omit it. \
    Kinds:
    #{entries(Taxonomy.work_product_kinds())}
    """
  end

  @doc """
  The system instructions for the sampled call tier: one intent
  line, no categories — the call insight row carries only a summary, so the
  prompt asks for exactly that and nothing invites drift.
  """
  @spec call_instructions() :: String.t()
  def call_instructions do
    """
    You label one tool call from its digest. Reply with a single JSON \
    object and nothing else:

    {"summary": "..."}

    summary: the call's intent — what it was trying to accomplish, \
    12 words or fewer.
    """
  end

  @doc """
  The system instructions for the session tier (ADR-0034).

  Two things it deliberately does not do. It never asks "did this succeed?" —
  `outcome` is one field among seven, prompted with definitions and no
  valence ordering, because a yes/no success question invites a yes. And it
  never offers `unknown` on any axis: `other` is the model's honest "none of
  these fit", `unknown` is ours, the degradation target for anything
  unparseable.

  `delivered` is described here as requiring a produced artifact, but the
  prompt is not what enforces it — `SessionInsight`'s changeset gates it on
  detector-proven work products and degrades to `partial` without one.
  """
  @spec session_instructions() :: String.t()
  def session_instructions do
    """
    You summarize one agent session from its digest. Reply with a single \
    JSON object and nothing else:

    {"purpose": "...", "narrative": "...", "primary_activity": "...", \
    "primary_domain": "...", "archetype": "...", "outcome": "...", \
    "work_context": {"name": "..."}, "topics": ["..."], "keywords": ["..."]}

    purpose: what this session set out to do, 20 words or fewer. Write it \
    from the opening request and the arc of the path, not from the last \
    turn alone.

    narrative: how the work actually went, 2-3 sentences, 60 words or fewer. \
    Say what was tried and where it ended. Do not restate the purpose.

    primary_activity — the session's dominant work, exactly one name:
    #{entries(Taxonomy.activities())}

    primary_domain — what the work was mostly about, exactly one name:
    #{entries(Taxonomy.domains())}

    archetype — the shape the session took, exactly one name:
    #{entries(Taxonomy.archetypes())}

    outcome — how the work ended, exactly one name:
    #{entries(Taxonomy.outcomes())}

    work_context: {"name": "..."}, the one project this session's work \
    belongs to. A leading "## work context" section is the observed evidence \
    and decides the project; repeat its first name. Otherwise a leading \
    "## known projects" section lists [name, repository] pairs this \
    organization already works on: choose the one the session's work serves \
    and repeat its name exactly, including planning, research or writing done \
    for it. Only when none fits, name the product, codebase or initiative the \
    work serves in 1-3 words. A project is never a vendor or tool the session \
    discussed, a file, a document title or a task description; those are \
    topics. Do not invent repositories or directories.

    topics: up to 8 named subjects the session concerned — products, \
    companies, codebases, files or documents — each named as the digest names \
    it.

    keywords: up to 5, each 1-3 lowercase words joined by hyphens.

    The digest's "## path" section may state that turns were elided; where it \
    does, the mix that follows is exact and covers every elided turn. Judge \
    the session from what you are shown and do not assume the rest.
    """
  end

  defp entries(entries) do
    Enum.map_join(entries, "\n", fn %{name: name, definition: definition} ->
      "- #{name}: #{definition}"
    end)
  end

  @doc """
  Extracts the label object from model output: the outermost `{...}` span,
  decoded. Anything without one decodable object is unparseable.
  """
  @spec parse(text :: term()) :: {:ok, map()} | {:error, :unparseable_label}
  def parse(text) when is_binary(text) do
    with {:ok, span} <- object_span(text),
         {:ok, %{} = decoded} <- Jason.decode(span) do
      {:ok, decoded}
    else
      _no_object -> {:error, :unparseable_label}
    end
  end

  def parse(_text), do: {:error, :unparseable_label}

  defp object_span(text) do
    with {open, _length} <- :binary.match(text, "{"),
         {close, _length} <- last_match(text, "}"),
         true <- close > open do
      {:ok, binary_part(text, open, close - open + 1)}
    else
      _not_found -> :error
    end
  end

  defp last_match(text, pattern) do
    case :binary.matches(text, pattern) do
      [] -> :nomatch
      matches -> List.last(matches)
    end
  end
end
