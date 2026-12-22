defmodule Ixway.Docs.Parser do
  @moduledoc """
  Reads one configuration-guide page into its sections, and a set of pages into
  the catalog `Ixway.Docs` embeds (`docs/configure/README.md` states the rules).

  It runs at compile time, so it depends on nothing but the standard library: a
  compile-time call into a module with project dependencies would make every
  edit to those recompile `Ixway.Docs`. A page that breaks a rule raises a
  `CompileError` naming the file and line, and the build stops there.

  What it checks is structure, the part a reader's link or Ask's citation
  depends on: one `#` title, an explicit kebab-case id on every `##` and `###`
  heading, unique within the page, the metadata comment after each `##`, and
  balanced `:::standalone` blocks and code fences, and every diagram a page
  draws, through the reader its caller passes (`Ixway.Docs` passes
  `Ixway.Docs.Diagram.read!/3`, so this module names no other). What it does
  not check — a
  key that names no setting, a link to a missing section, a section over its
  size — is a drift test in `Ixway.DocsTest`, because those depend on more than
  one file.
  """

  @id ~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/
  @heading ~r/\A(\#{1,6})(?:\s+(.*?))?\s*\z/
  # Earmark's attribute syntax keeps published ExDoc anchors identical to the
  # in-app guide. Accept the original spelling for existing author fixtures.
  @with_id ~r/\A(.*?)\s*\{(?::\s+)?#([^}]*)\}\z/
  @metadata ~r/\A<!--\s*doc:(.*?)-->\z/
  @attribute ~r/\A\s*([a-z_]+)="([^"]*)"/
  @access ~r/\A[a-z_]+\z/
  @fields ~w(summary keys keywords access)
  @link ~r/\[[^\]\n]*\]\(([^)\s]*)\)/
  @code_span ~r/`[^`\n]*`/
  @review ~r/[ \t]*<!--\s*review:.*?-->/
  @divider ~r/\A\s*\|?[\s:|-]*-[\s:|-]*\|?\s*\z/
  @diagram ~r/\A\{:\s*diagram="([^"]*)"(?:\s+alt="([^"]*)")?\s*\}\z/

  @type section :: %{
          id: String.t(),
          page: String.t(),
          anchor: String.t(),
          title: String.t(),
          summary: String.t(),
          keys: [String.t()],
          keywords: [String.t()],
          access: atom() | nil,
          level: 2 | 3,
          parent: String.t() | nil,
          subsections: [String.t()],
          text: String.t(),
          line: pos_integer()
        }

  @type page :: %{
          slug: String.t(),
          file: Path.t(),
          title: String.t(),
          intro: String.t(),
          body: String.t(),
          sections: [section()],
          anchors: [String.t()],
          links: [{href :: String.t(), line :: pos_integer()}],
          # The reader's tree (`Ixway.Docs.Diagram.tree()`), by name.
          diagrams: %{String.t() => term()},
          reviews: non_neg_integer()
        }

  @type glossary_entry :: %{
          term: String.t(),
          code: String.t() | nil,
          definition: String.t() | nil,
          see: String.t() | nil,
          section: String.t()
        }

  @type catalog :: %{pages: [page()], sections: [section()], hash: String.t()}

  @doc "The page files under each of `roots`, relative to `base`: every `*.md` but `README.md`."
  @spec sources(base :: Path.t(), roots :: [Path.t()]) :: [Path.t()]
  def sources(base, roots) do
    roots
    |> Enum.flat_map(&Path.wildcard(Path.join([base, &1, "*.md"])))
    |> Enum.reject(&(Path.basename(&1) == "README.md"))
    |> Enum.sort()
  end

  @doc "The diagram files under each of `roots`, relative to `base`: every `diagrams/*.svg`."
  @spec diagrams(base :: Path.t(), roots :: [Path.t()]) :: [Path.t()]
  def diagrams(base, roots) do
    roots
    |> Enum.flat_map(&Path.wildcard(Path.join([base, &1, "diagrams", "*.svg"])))
    |> Enum.sort()
  end

  @typedoc """
  Reads one diagram: its path, then the page file and line that draw it, for
  errors. Raises a `CompileError` when the diagram cannot be drawn.
  """
  @type diagram_reader :: (Path.t(), Path.t(), pos_integer() -> term())

  @doc """
  Parse the pages at `paths` and order them by `order` (slugs), the rest by
  slug. `read_diagram` reads each diagram a page draws; without one, a page
  that draws a diagram fails.
  """
  @spec catalog!(
          paths :: [Path.t()],
          order :: [String.t()],
          read_diagram :: diagram_reader()
        ) :: catalog()
  # The paths are the repository's own page files, globbed at compile time;
  # no request supplies one.
  # sobelow_skip ["Traversal.FileModule"]
  def catalog!(paths, order, read_diagram \\ &no_reader/3) do
    sources = Enum.map(paths, &{&1, File.read!(&1)})

    pages =
      sources
      |> Enum.map(fn {path, source} -> parse!(path, source, read_diagram) end)
      |> unique_slugs!()
      |> Enum.sort_by(&{position(order, &1.slug), &1.slug})

    # A diagram is part of what a page says, so editing one changes the hash.
    diagrams = pages |> Enum.map(&Enum.sort(&1.diagrams)) |> :erlang.term_to_binary()

    hash =
      :sha256
      |> :crypto.hash([
        Enum.map(sources, fn {path, source} -> [Path.basename(path), source] end),
        diagrams
      ])
      |> Base.encode16(case: :lower)
      |> binary_part(0, 12)

    %{pages: pages, sections: Enum.flat_map(pages, & &1.sections), hash: hash}
  end

  defp position(order, slug) do
    Enum.find_index(order, &(&1 == slug)) || length(order)
  end

  defp unique_slugs!(pages) do
    case pages |> Enum.group_by(& &1.slug) |> Enum.find(&match?({_slug, [_, _ | _]}, &1)) do
      nil ->
        pages

      {slug, [first, second | _]} ->
        fail(second.file, 1, "two pages named `#{slug}`: #{first.file} and this one")
    end
  end

  @doc "Parse one page. `file` names it in errors and gives its slug."
  @spec parse!(file :: Path.t(), source :: String.t(), read_diagram :: diagram_reader()) ::
          page()
  def parse!(file, source, read_diagram \\ &no_reader/3) do
    state = %{
      file: file,
      slug: Path.basename(file, ".md"),
      title: nil,
      intro: [],
      body: [],
      sections: [],
      current: nil,
      ids: %{},
      links: [],
      diagrams: %{},
      read_diagram: read_diagram,
      fence: nil,
      standalone: nil,
      expect_meta: nil,
      optional_meta: nil,
      parent: nil,
      reviews: 0
    }

    source
    |> String.replace("\r\n", "\n")
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reduce(state, &line/2)
    |> finish()
  end

  # A review comment marks a claim for a reviewer. It is counted and dropped
  # before anything else reads the line; inside a code fence it is code.
  defp line({text, n}, %{fence: nil} = state) do
    stripped = Regex.replace(@review, text, "")

    if String.contains?(stripped, "<!-- review:"),
      do: fail(state.file, n, "a review comment must open and close on one line")

    reviews = state.reviews + length(Regex.scan(@review, text))
    stripped = if String.trim(stripped) == "", do: "", else: stripped
    step({stripped, n}, %{state | reviews: reviews})
  end

  defp line(numbered, state), do: step(numbered, state)

  # The line after a `##` heading (blank lines aside) must be its metadata.
  defp step({text, n}, %{expect_meta: heading} = state) when not is_nil(heading) do
    cond do
      String.trim(text) == "" ->
        state

      captures = Regex.run(@metadata, String.trim(text)) ->
        meta = metadata!(state.file, n, Enum.at(captures, 1), nil)
        current = Map.merge(state.current, meta)
        %{state | expect_meta: nil, current: current, parent: current}

      true ->
        fail(
          state.file,
          n,
          "the ## heading on line #{heading} needs its metadata on the next line: " <>
            ~s(<!-- doc: summary="…" keys="…" keywords="…" access="…" -->)
        )
    end
  end

  # A `###` may carry its own metadata on the next line; it inherits the rest.
  defp step({text, n}, %{optional_meta: heading} = state) when not is_nil(heading) do
    cond do
      String.trim(text) == "" ->
        state

      captures = Regex.run(@metadata, String.trim(text)) ->
        meta = metadata!(state.file, n, Enum.at(captures, 1), state.current)
        %{state | optional_meta: nil, current: Map.merge(state.current, meta)}

      # No metadata: the blank lines held back above become one.
      true ->
        step({text, n}, content(%{state | optional_meta: nil}, ""))
    end
  end

  defp step({text, _n}, %{fence: open} = state) when not is_nil(open) do
    state = content(state, text)
    if fence?(text), do: %{state | fence: nil}, else: state
  end

  defp step({text, n}, state) do
    trimmed = String.trim(text)

    cond do
      fence?(text) -> %{content(state, text) | fence: n}
      trimmed == ":::standalone" -> open_standalone(state, text, n)
      trimmed == ":::" -> close_standalone(state, text, n)
      String.starts_with?(trimmed, ":::") -> fail(state.file, n, "unknown block `#{trimmed}`")
      captures = Regex.run(@heading, text) -> heading(state, captures, n)
      String.starts_with?(trimmed, "<!--") -> fail(state.file, n, stray_comment())
      String.starts_with?(trimmed, "{: diagram") -> diagram(state, trimmed, n)
      true -> state |> content(text) |> links(text, n)
    end
  end

  defp stray_comment,
    do:
      "an HTML comment is allowed only on the line after a ## or ### heading, as its doc: " <>
        "metadata, or as a <!-- review: … --> note"

  @spec no_reader(path :: String.t(), file :: String.t(), line :: pos_integer()) :: no_return()
  defp no_reader(_path, file, line),
    do: fail(file, line, "a diagram needs a reader; Ixway.Docs passes Ixway.Docs.Diagram.read!/3")

  defp fence?(text), do: text |> String.trim_leading() |> String.starts_with?("```")

  # `{: diagram="name" alt="…"}` on its own line draws `diagrams/<name>.svg`
  # from beside the page. The body keeps the line for the renderer; a section's
  # text, which Ask reads, says the alt text instead.
  defp diagram(state, text, n) do
    case Regex.run(@diagram, text) do
      [_, name | alt] ->
        alt = alt |> List.first("") |> String.trim()

        cond do
          not Regex.match?(@id, name) ->
            fail(
              state.file,
              n,
              "diagram `#{name}` must be kebab-case: lowercase words and digits"
            )

          alt == "" ->
            fail(state.file, n, ~s(a diagram needs alt text: {: diagram="#{name}" alt="…"}))

          Map.has_key?(state.diagrams, name) ->
            fail(state.file, n, "diagram `#{name}` is already drawn on this page")

          true ->
            path = Path.join([Path.dirname(state.file), "diagrams", name <> ".svg"])
            tree = state.read_diagram.(path, state.file, n)

            %{state | diagrams: Map.put(state.diagrams, name, tree)}
            |> content("Diagram: " <> alt)
            |> then(&%{&1 | body: [text | tl(&1.body)]})
        end

      nil ->
        fail(state.file, n, ~s(malformed diagram; write {: diagram="name" alt="…"}))
    end
  end

  defp open_standalone(%{standalone: nil} = state, text, n),
    do: %{content(state, text) | standalone: n}

  defp open_standalone(state, _text, n),
    do: fail(state.file, n, "a :::standalone block nested in the one on line #{state.standalone}")

  defp close_standalone(%{standalone: nil} = state, _text, n),
    do: fail(state.file, n, "`:::` closes no block")

  defp close_standalone(state, text, _n), do: %{content(state, text) | standalone: nil}

  defp heading(state, [_, "#" | rest], n) do
    title = List.first(rest) || ""

    cond do
      state.title -> fail(state.file, n, "a second `#` title; a page has one")
      state.current || state.sections != [] -> fail(state.file, n, "the `#` title comes first")
      true -> %{state | title: title}
    end
  end

  defp heading(state, [_, hashes | rest], n) when byte_size(hashes) in [2, 3] do
    level = byte_size(hashes)
    {title, anchor} = heading_id!(state, List.first(rest) || "", n)

    cond do
      state.standalone ->
        fail(state.file, n, "a heading inside a :::standalone block; put the block in a section")

      is_nil(state.title) ->
        fail(state.file, n, "the page needs a `#` title before its first section")

      level == 3 and is_nil(state.parent) ->
        fail(state.file, n, "a ### heading before any ## section")

      true ->
        state = %{state | ids: Map.put(state.ids, anchor, n)}
        heading_at(level, state, title, anchor, n)
    end
  end

  defp heading(state, _captures, n),
    do: fail(state.file, n, "only ## and ### headings may follow the `#` title")

  defp heading_at(2, state, title, anchor, n) do
    section = new_section(state, 2, title, anchor, n, nil)
    body(%{close_section(state) | current: section, expect_meta: n}, section.body_line)
  end

  # A `###` is a section of its own: its parent's summary, keywords and access
  # unless its own metadata says otherwise, and no keys unless it names some.
  defp heading_at(3, state, title, anchor, n) do
    inherited = Map.take(state.parent, [:summary, :keywords, :access])

    section =
      state
      |> new_section(3, title, anchor, n, state.parent.id)
      |> Map.merge(inherited)
      |> Map.put(:keys, [])

    body(%{close_section(state) | current: section, optional_meta: n}, section.body_line)
  end

  defp new_section(state, level, title, anchor, n, parent) do
    heading = heading_line(level, title, anchor)

    %{
      id: state.slug <> "#" <> anchor,
      page: state.slug,
      anchor: anchor,
      title: title,
      level: level,
      parent: parent,
      subsections: [],
      lines: [heading],
      line: n,
      body_line: heading
    }
  end

  defp heading_line(level, title, anchor),
    do: String.duplicate("#", level) <> " " <> title <> " {#" <> anchor <> "}"

  defp heading_id!(state, text, n) do
    case Regex.run(@with_id, text) do
      [_, title, anchor] ->
        cond do
          not Regex.match?(@id, anchor) ->
            fail(state.file, n, "id `#{anchor}` must be kebab-case: lowercase words and digits")

          Map.has_key?(state.ids, anchor) ->
            fail(state.file, n, "id `#{anchor}` is already used on line #{state.ids[anchor]}")

          true ->
            {title, anchor}
        end

      nil ->
        fail(state.file, n, "a heading needs an explicit id: `## Title {: #title}`")
    end
  end

  defp metadata!(file, n, raw, inherited), do: metadata!(file, n, raw, inherited, %{})

  defp metadata!(file, n, raw, inherited, acc) do
    case Regex.run(@attribute, raw) do
      [whole, name, value] ->
        cond do
          name not in @fields ->
            fail(file, n, "unknown metadata field `#{name}`")

          Map.has_key?(acc, name) ->
            fail(file, n, "metadata field `#{name}` is given twice")

          true ->
            metadata!(
              file,
              n,
              binary_slice(raw, byte_size(whole)..-1//1),
              inherited,
              Map.put(acc, name, value)
            )
        end

      nil ->
        if String.trim(raw) == "",
          do: fields!(file, n, acc, inherited),
          else:
            fail(file, n, ~s(malformed metadata near `#{String.trim(raw)}`; write name="value"))
    end
  end

  # `inherited` is the `##` section a `###` sits in, or nil for a `##`, whose
  # summary is required. A field the comment gives replaces the inherited one;
  # `keys` is never inherited.
  defp fields!(file, n, fields, inherited) do
    validate!(file, n, fields, inherited)

    own =
      fields
      |> Enum.map(fn {name, raw} -> {String.to_existing_atom(name), field(name, raw)} end)
      |> Enum.reject(&match?({_name, :inherit}, &1))
      |> Map.new()

    (inherited || %{summary: nil, keywords: [], access: nil})
    |> Map.take([:summary, :keywords, :access])
    |> Map.merge(own)
    |> Map.put(:keys, words(fields["keys"]))
  end

  defp validate!(file, n, fields, inherited) do
    summary = String.trim(Map.get(fields, "summary", ""))
    access = String.trim(Map.get(fields, "access", ""))

    cond do
      summary == "" and is_nil(inherited) ->
        fail(file, n, "a section needs a summary")

      access != "" and not Regex.match?(@access, access) ->
        fail(file, n, "access `#{access}` is not an action name")

      true ->
        :ok
    end
  end

  defp field("summary", raw), do: if(String.trim(raw) == "", do: :inherit, else: String.trim(raw))

  # Authored in this repository and read at compile time, so the atom table is
  # bounded by the pages themselves.
  # sobelow_skip ["DOS.StringToAtom"]
  defp field("access", raw),
    do: if(String.trim(raw) == "", do: nil, else: String.to_atom(String.trim(raw)))

  defp field(_list, raw), do: words(raw)

  defp words(nil), do: []
  defp words(value), do: String.split(value)

  defp content(%{current: nil} = state, text),
    do: body(%{state | intro: [text | state.intro]}, text)

  defp content(state, text),
    do: body(%{state | current: %{state.current | lines: [text | state.current.lines]}}, text)

  defp body(state, text), do: %{state | body: [text | state.body]}

  defp links(state, text, n) do
    found =
      @code_span
      |> Regex.replace(text, "")
      |> then(&Regex.scan(@link, &1, capture: :all_but_first))
      |> Enum.map(fn [href] -> {href, n} end)

    %{state | links: Enum.reverse(found, state.links)}
  end

  defp close_section(%{current: nil} = state), do: state

  defp close_section(%{current: current} = state) do
    section =
      current
      |> Map.put(:text, current.lines |> Enum.reverse() |> join())
      |> Map.drop([:lines, :body_line])

    %{state | sections: [section | state.sections], current: nil}
  end

  defp finish(state) do
    cond do
      state.fence ->
        fail(state.file, state.fence, "a code fence opened here is never closed")

      state.standalone ->
        fail(state.file, state.standalone, "a :::standalone block opened here is never closed")

      state.expect_meta ->
        fail(state.file, state.expect_meta, "the ## heading here needs its metadata")

      is_nil(state.title) ->
        fail(state.file, 1, "the page needs a `#` title")

      true ->
        :ok
    end

    state = close_section(state)
    sections = state.sections |> Enum.reverse() |> with_subsections()

    %{
      slug: state.slug,
      file: state.file,
      title: state.title,
      intro: state.intro |> Enum.reverse() |> join(),
      body: state.body |> Enum.reverse() |> join(),
      sections: sections,
      anchors: Enum.map(sections, & &1.anchor),
      links: Enum.reverse(state.links),
      diagrams: state.diagrams,
      reviews: state.reviews
    }
  end

  defp with_subsections(sections) do
    children = sections |> Enum.filter(& &1.parent) |> Enum.group_by(& &1.parent, & &1.anchor)
    Enum.map(sections, &%{&1 | subsections: Map.get(children, &1.id, [])})
  end

  defp join(lines), do: lines |> Enum.join("\n") |> String.trim()

  @doc """
  The glossary page's entries: one per row of every pipe table, outside fenced
  code. By header: the first column is the term, one headed "Code…" the code
  name (backticks dropped), one headed "…meaning…" or "…definition…" the
  definition (else the last column), and one headed "Page" or "See" the
  section its link names (`"slug#id"`).
  """
  @spec glossary(page :: page()) :: [glossary_entry()]
  def glossary(page) do
    Enum.flat_map(page.sections, fn section ->
      section.text
      |> String.split("\n")
      |> unfenced()
      |> tables()
      |> Enum.flat_map(&entries(&1, section.id))
    end)
  end

  defp unfenced(lines) do
    {kept, _fenced} =
      Enum.reduce(lines, {[], false}, fn line, {kept, fenced} ->
        cond do
          fence?(line) -> {kept, not fenced}
          fenced -> {kept, true}
          true -> {[line | kept], false}
        end
      end)

    Enum.reverse(kept)
  end

  defp tables([header, divider | rest]) do
    if row?(header) and Regex.match?(@divider, divider) do
      {rows, rest} = Enum.split_while(rest, &row?/1)
      [{cells(header), Enum.map(rows, &cells/1)} | tables(rest)]
    else
      tables([divider | rest])
    end
  end

  defp tables(_lines), do: []

  defp row?(line), do: line |> String.trim_leading() |> String.starts_with?("|")

  defp cells(line) do
    line
    |> String.trim()
    |> String.trim_leading("|")
    |> String.trim_trailing("|")
    |> String.split("|")
    |> Enum.map(&String.trim/1)
  end

  defp entries({header, rows}, section) do
    column = fn pattern -> Enum.find_index(header, &(&1 =~ pattern)) end
    code = column.(~r/\Acode/i)
    definition = column.(~r/meaning|definition/i) || length(header) - 1
    see = column.(~r/\A(page|see)\b/i)

    for [term | _] = row <- rows do
      %{
        term: term,
        code: cell(row, code) && String.replace(cell(row, code), "`", ""),
        definition: cell(row, definition),
        see: see_target(cell(row, see)),
        section: section
      }
    end
  end

  defp cell(_row, nil), do: nil
  defp cell(row, index), do: Enum.at(row, index)

  defp see_target(nil), do: nil

  defp see_target(text) do
    case Regex.run(~r/\]\(([a-z0-9-]+)\.md(?:#([a-z0-9-]+))?\)/, text) do
      [_, slug] -> slug
      [_, slug, anchor] -> slug <> "#" <> anchor
      nil -> nil
    end
  end

  defp fail(file, line, description),
    do: raise(CompileError, file: file, line: line, description: description)
end
