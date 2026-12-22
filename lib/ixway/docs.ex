defmodule Ixway.Docs do
  @moduledoc """
  The configuration guide: every page under `docs/configure/`, embedded at
  compile time and read as sections (`docs/configure/README.md` states the
  authoring rules).

  The pages are compiled in, with an `@external_resource` per file (and per
  diagram under each root's `diagrams/`) and `__mix_recompile__?/0` for a
  file added or removed, so a release carries no
  `docs/` directory and reading a section is a lookup, never file I/O. A page
  that breaks the grammar fails the build (`Ixway.Docs.Parser`). Missing
  guide pages also fail the build, including when container inputs omit them.

  A section is a `##` or `###` heading and the text up to the next one. Its
  full id is `<page slug>#<heading id>`, the address a reader's link and Ask's
  `docs:<id>` citation share. A `##` carries metadata; a `###` inherits its
  parent's summary, keywords and access unless it carries its own, and owns
  no setting keys unless it names some. `parent` names a `###`'s `##`, and a
  `##` lists its `subsections`.

  `<!-- review: … -->` comments mark claims awaiting review. The parser drops
  them from every text and counts them per page (`page.reviews`).

  This module reads no database and depends on nothing in the web layer, so
  Ask's core may call it. Every query takes the catalog as an optional last
  argument; it defaults to the compiled one, and a test passes one built from
  fixtures with `Ixway.Docs.Parser.catalog!/2`.

  The settings reference is generated, not a page here:
  `Ixway.Docs.SettingsReference`.
  """

  alias Ixway.Docs.Parser

  @root Path.expand("../..", __DIR__)

  # `config/test.exs` adds a fixture root, so `/docs` has a page to render
  # before the guide's own pages exist.
  @roots Application.compile_env(:ixway, [__MODULE__, :roots], ["docs/configure"])

  # The index groups the required guides by task. Other configured articles follow them.
  @guide_groups [
    {"Getting started", ~w(how-ixway-is-configured a-requests-path coding-harness-mcp)},
    {"Configuring the gateway",
     ~w(providers-and-models local-inference routing-profiles routing-policy judges-and-experiments pricing optimization)},
    {"Routing strategies",
     ~w(routing-strategy-stage routing-strategy-system-one routing-strategy-classifier routing-strategy-capability routing-strategy-economic routing-strategy-task-intent)},
    {"Administration",
     ~w(access organization data-and-privacy bill-of-materials intelligence instance)},
    {"Reference", ~w(glossary settings-reference)}
  ]
  @order Enum.flat_map(@guide_groups, &elem(&1, 1))

  # Which pages explain a Configure area, and a tab of it. An entry is a page
  # slug (all its sections) or a full section id. A tab not listed falls back
  # to its area's entry. The area and tab names are `IxwayWeb.Configure`'s.
  # The first entry is the one a Configure page's Docs button opens
  # (`guide_url/2`), so a tab names its own section before its page.
  @areas %{
    {"setup", nil} => ~w(how-ixway-is-configured a-requests-path coding-harness-mcp),
    {"mcp-changes", nil} => ~w(coding-harness-mcp#plans how-ixway-is-configured),
    {"providers", nil} => ~w(providers-and-models),
    {"providers", "subscriptions"} => ~w(providers-and-models#chatgpt-connections),
    {"providers", "pools"} => ~w(providers-and-models#subscription-pools),
    {"providers", "local"} => ~w(providers-and-models#self-hosted-engines),
    {"providers", "cloud"} => ~w(providers-and-models#adding-a-provider),
    {"routing", nil} => ~w(routing-profiles routing-policy judges-and-experiments),
    {"routing", "profiles"} => ~w(routing-profiles),
    {"routing", "policy"} => ~w(routing-policy),
    {"routing", "advanced"} => ~w(
      routing-policy#unclassified-models routing-policy#strategy-settings
      routing-policy#profile-option-overrides routing-policy#external-router-timing
      routing-policy#on-path-consent routing-policy#dispatch-and-batches
      routing-policy#holdout
    ),
    {"routing", "judges"} => ~w(judges-and-experiments),
    {"routing", "experiments"} => ~w(judges-and-experiments),
    {"pricing", nil} => ~w(pricing),
    {"pricing", "prices"} => ~w(pricing#price-table pricing),
    {"pricing", "baseline"} => ~w(pricing#savings-baseline pricing),
    {"optimization", nil} => ~w(optimization),
    {"optimization", "shaping"} => ~w(optimization#compression optimization),
    {"access", "permissions"} => ~w(access#accounts-and-roles access),
    {"optimization", "caching"} =>
      ~w(optimization#prompt-cache optimization#semantic-cache optimization),
    {"optimization", "prompt_cache"} => ~w(optimization#prompt-cache optimization),
    {"optimization", "semantic_cache"} => ~w(optimization#semantic-cache optimization),
    {"access", nil} => ~w(access),
    {"access", "accounts"} => ~w(access#accounts-and-roles access),
    {"access", "projects"} => ~w(access#projects access),
    {"access", "credentials"} => ~w(access#keys access),
    {"access", "secrets"} => ~w(access#secrets access),
    {"access", "security"} => ~w(access#sign-in access),
    {"organization", nil} => ~w(organization),
    {"organization", "units"} => ~w(organization#managing-units organization),
    {"organization", "people"} => ~w(organization#people organization),
    {"organization", "unassigned"} => ~w(organization#unassigned-activity organization),
    {"data", nil} => ~w(data-and-privacy bill-of-materials),
    {"intelligence", nil} => ~w(intelligence),
    {"intelligence", "overview"} => ~w(intelligence#readiness intelligence),
    {"intelligence", "connections"} => ~w(intelligence#connections intelligence),
    {"intelligence", "labeling"} => ~w(intelligence#labeling-backends intelligence),
    {"intelligence", "categories"} => ~w(intelligence#categorical-trial intelligence),
    {"intelligence", "ask"} => ~w(intelligence#ask intelligence),
    {"intelligence", "local"} => ~w(intelligence#local-intelligence intelligence),
    {"intelligence", "advanced"} => ~w(intelligence#sessions intelligence),
    {"instance", nil} => ~w(instance),
    {"instance", "system"} => ~w(instance#request-limits instance),
    {"instance", "operations"} => ~w(instance#operations instance),
    {"instance", "integrations"} => ~w(instance#metrics instance),
    {"instance", "topology"} => ~w(instance#topology how-ixway-is-configured instance)
  }

  @stopwords ~w(a an and are can do does for how i in is it my of on or the to what when where which why with)

  @paths Parser.sources(@root, @roots)
  @diagrams Parser.diagrams(@root, @roots)
  for path <- @paths ++ @diagrams, do: @external_resource(path)
  @catalog Parser.catalog!(@paths, @order, &Ixway.Docs.Diagram.read!/3)

  @missing_pages @order -- Enum.map(@catalog.pages, & &1.slug)
  if @missing_pages != [] do
    raise CompileError,
      file: __ENV__.file,
      description:
        "configuration guide is missing required pages: #{Enum.join(@missing_pages, ", ")}. " <>
          "Include docs/configure in the build inputs."
  end

  @doc false
  @spec __mix_recompile__?() :: boolean()
  def __mix_recompile__?,
    do: Parser.sources(@root, @roots) != @paths or Parser.diagrams(@root, @roots) != @diagrams

  @type section :: Parser.section()
  @type page :: Parser.page()
  @typedoc "The compiled configuration guide and its indexes."
  @type catalog :: Parser.catalog()
  @type glossary_entry :: Parser.glossary_entry()

  @doc "The compiled catalog."
  @spec catalog() :: catalog()
  def catalog, do: @catalog

  @doc "Every page, in reading order."
  @spec pages(catalog :: catalog()) :: [page()]
  def pages(catalog \\ catalog()), do: catalog.pages

  @doc "The guide index in reading order, including any additional configured pages."
  @spec guide_groups() :: [{String.t(), [page()]}]
  def guide_groups do
    by_slug = Map.new(pages(), &{&1.slug, &1})

    groups =
      Enum.map(@guide_groups, fn {title, slugs} ->
        {title, Enum.map(slugs, &Map.fetch!(by_slug, &1))}
      end)

    case Enum.reject(pages(), &(&1.slug in @order)) do
      [] -> groups
      additional -> groups ++ [{"More guides", additional}]
    end
  end

  @doc "The page with this slug, or `nil`."
  @spec page(slug :: String.t(), catalog :: catalog()) :: page() | nil
  def page(slug, catalog \\ catalog()), do: Enum.find(catalog.pages, &(&1.slug == slug))

  @doc "Every section, in reading order."
  @spec sections(catalog :: catalog()) :: [section()]
  def sections(catalog \\ catalog()), do: catalog.sections

  @doc """
  The section `id` (`<slug>#<id>`) names, or `nil`.
  """
  @spec section(id :: String.t(), catalog :: catalog()) :: section() | nil
  def section(id, catalog \\ catalog()) when is_binary(id) do
    case String.split(id, "#", parts: 2) do
      [slug, anchor] ->
        Enum.find(catalog.sections, &(&1.page == slug and &1.anchor == anchor))

      [_slug] ->
        nil
    end
  end

  @doc """
  The section that explains setting `key`: the one whose metadata lists it, or
  `nil`. Each key belongs to exactly one section; `Ixway.DocsTest` holds that.
  """
  @spec for_key(key :: String.t(), catalog :: catalog()) :: section() | nil
  def for_key(key, catalog \\ catalog()), do: Enum.find(catalog.sections, &(key in &1.keys))

  @doc """
  The sections that explain a Configure area, or one of its tabs (`nil` for
  the area as a whole). An area with no entry has none.
  """
  @spec for_area(area :: String.t(), tab :: String.t() | nil, catalog :: catalog()) ::
          [section()]
  def for_area(area, tab \\ nil, catalog \\ catalog()) do
    area
    |> area_targets(tab)
    |> Enum.flat_map(fn target ->
      if String.contains?(target, "#"),
        do: List.wrap(section(target, catalog)),
        else: Enum.filter(catalog.sections, &(&1.page == target))
    end)
    |> Enum.uniq_by(& &1.id)
  end

  @doc """
  Where a Configure area's Docs button opens: the first entry for the tab (or
  the area, for a tab not listed) that names a page or section in the guide,
  and the guide's index, `/docs`, when none does.
  """
  @spec guide_url(area :: String.t(), tab :: String.t() | nil, catalog :: catalog()) ::
          String.t()
  def guide_url(area, tab \\ nil, catalog \\ catalog()) do
    area
    |> area_targets(tab)
    |> Enum.find(&(section(&1, catalog) || page(&1, catalog)))
    |> case do
      nil -> "/docs"
      target -> url(target)
    end
  end

  defp area_targets(area, tab),
    do: Map.get_lazy(@areas, {area, tab}, fn -> Map.get(@areas, {area, nil}, []) end)

  @doc """
  Sections matching `query`, best first. Deterministic: each word of the query
  scores against the section's keys, keywords, title and summary, in that
  order of weight, after a crude stem ("routing" meets "route"). Ties keep
  reading order. A query that matches nothing returns `[]`.
  """
  @spec search(query :: String.t(), catalog :: catalog()) :: [section()]
  def search(query, catalog \\ catalog()) when is_binary(query) do
    terms = query |> terms() |> Enum.reject(&(&1 in @stopwords))

    catalog.sections
    |> Enum.with_index()
    |> Enum.map(fn {section, index} -> {score(section, terms), index, section} end)
    |> Enum.filter(fn {score, _index, _section} -> score > 0 end)
    |> Enum.sort_by(fn {score, index, _section} -> {-score, index} end)
    |> Enum.map(fn {_score, _index, section} -> section end)
  end

  defp score(section, terms) do
    keys = MapSet.new(section.keys)
    key_words = section.keys |> Enum.flat_map(&String.split(&1, ~r/[._]/)) |> stems()
    keywords = stems(section.keywords)
    title = section.title |> terms() |> stems()
    summary = section.summary |> terms() |> stems()

    Enum.reduce(terms, 0, fn term, total ->
      stem = stem(term)

      total +
        if(MapSet.member?(keys, term), do: 8, else: 0) +
        if(MapSet.member?(key_words, stem), do: 3, else: 0) +
        if(MapSet.member?(keywords, stem), do: 4, else: 0) +
        if(MapSet.member?(title, stem), do: 4, else: 0) +
        if MapSet.member?(summary, stem), do: 1, else: 0
    end)
  end

  defp terms(text) do
    text
    |> String.downcase()
    |> String.split(~r/[^a-z0-9_.]+/, trim: true)
    |> Enum.map(&String.trim(&1, "."))
    |> Enum.reject(&(String.length(&1) < 2))
  end

  defp stems(words), do: MapSet.new(words, &(&1 |> String.downcase() |> stem()))

  # {suffix, replacement, shortest word it applies to}, first match wins.
  @suffixes [
    {"ies", "y", 4},
    {"ing", "", 6},
    {"ed", "", 5},
    {"es", "", 5},
    {"s", "", 4},
    {"e", "", 4}
  ]

  defp stem(word) do
    Enum.find_value(@suffixes, word, fn {suffix, replacement, shortest} ->
      if String.ends_with?(word, suffix) and byte_size(word) >= shortest,
        do: String.replace_suffix(word, suffix, replacement)
    end)
  end

  @doc "The glossary: one entry per row of the `glossary` page's tables."
  @spec glossary(catalog :: catalog()) :: [glossary_entry()]
  def glossary(catalog \\ catalog()) do
    case page("glossary", catalog) do
      nil -> []
      page -> Parser.glossary(page)
    end
  end

  @doc """
  The application version and a hash of the pages' content, as
  `"<version>+<hash>"`. It changes whenever a page does, so a cached read can
  key on it.
  """
  @spec version(catalog :: catalog()) :: String.t()
  def version(catalog \\ catalog()), do: "#{Application.spec(:ixway, :vsn)}+#{catalog.hash}"

  @doc """
  Where a page or section is read in the app: `"routing-policy"` is
  `/docs/routing-policy`, `"routing-policy#locked-defaults"` is
  `/docs/routing-policy#locked-defaults`.
  """
  @spec url(target :: String.t() | section()) :: String.t()
  def url(%{id: id}), do: url(id)
  def url(target) when is_binary(target), do: "/docs/" <> target

  @doc """
  A section's Markdown for a reader on this install: a `:::standalone` block is
  dropped when `managed?`, and otherwise kept without its markers.
  """
  @spec markdown(section :: section(), managed? :: boolean()) :: String.t()
  def markdown(section, managed?) do
    {lines, _state} =
      section.text
      |> String.split("\n")
      |> Enum.reduce({[], {false, false}}, &standalone(&1, &2, managed?))

    lines |> Enum.reverse() |> Enum.join("\n") |> String.replace(~r/\n{3,}/, "\n\n")
  end

  # The state is {inside a standalone block?, inside a code fence?}.
  defp standalone(line, {lines, {inside, true}}, managed?),
    do: {keep(line, lines, inside and managed?), {inside, not fenced?(line)}}

  defp standalone(line, {lines, {inside, false}}, managed?) do
    case String.trim(line) do
      ":::standalone" -> {lines, {true, false}}
      ":::" when inside -> {lines, {false, false}}
      _other -> {keep(line, lines, inside and managed?), {inside, fenced?(line)}}
    end
  end

  defp keep(_line, lines, true = _dropped), do: lines
  defp keep(line, lines, false), do: [line | lines]

  defp fenced?(line), do: line |> String.trim_leading() |> String.starts_with?("```")
end
