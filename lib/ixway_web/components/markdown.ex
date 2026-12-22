defmodule IxwayWeb.Markdown do
  @moduledoc """
  ixway's one Markdown renderer: bounded, parsed into data, and drawn through
  HEEx, which escapes every interpolation. There is no `raw/1` on this path and
  no Markdown dependency (ADR-0069), so a `<script>` in the text is characters
  on a page. Anything a grammar does not cover survives as the text it was.

  Two grammars share it, chosen by `:profile`:

    * `:answer` — what Ask renders a model's answer with (`IxwayWeb.AskAnswer`):
      headings demoted one level, paragraphs, fenced code, bullet and numbered
      lists, pipe tables, and inline code and bold. A UUID in `:targets` links
      to its drill, and a `docs:<section-id>` in `:targets` (bare or as a code
      span) links to the section in-app, labelled with the section's title; a
      `setting:<key>` in `:targets` links to the setting's row the same way. It is deliberately the grammar Ask always had: widening it
      would change how existing answers read.
    * `:docs` — the configuration guide's authoring grammar
      (`docs/configure/README.md`): `##` and `###` headings carrying their
      `{#id}` as the element id, emphasis, links, lists nested one level,
      `> ` notes, `:::standalone` blocks and `{: diagram="name" alt="…"}`
      lines. A relative `page.md#id` link is rewritten to `/docs/page#id`; a
      link of any other form renders as its text, because the guide links
      nowhere outside itself.

  A diagram is drawn from the tree `Ixway.Docs.Diagram` read at compile time
  (`:diagrams`, by name): an allowlist of SVG elements and attributes, every
  attribute value and text escaped as it is written out. A diagram the map
  does not hold renders as its alt text.
  """

  use IxwayWeb, :html

  @uuid ~r/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/
  @doc_citation ~r/docs:[a-z0-9-]+#[a-z0-9-]+/
  @setting_citation ~r/setting:[a-z][a-z0-9_]*(?:\.[a-z0-9_]+)+/
  @answer_inline ~r/(`[^`]+`)|(\*\*[^*\n]+\*\*)|(#{Regex.source(@uuid)})|(#{Regex.source(@doc_citation)})|(#{Regex.source(@setting_citation)})/
  @docs_inline ~r/(`[^`]+`)|(\[[^\]\n]+\]\([^)\s]+\))|(\*\*[^*\n]+\*\*)|(\*[^*\s][^*\n]*\*)/
  @link ~r/\A\[([^\]\n]+)\]\(([^)\s]+)\)\z/
  @guide_link ~r/\A([a-z0-9-]+)\.md(#[a-z0-9-]+)?\z/
  @anchor ~r/\A#[a-z0-9-]+\z/
  @heading ~r/^(\#{1,6})\s+(.*)$/
  @heading_id ~r/\A(.*?)\s*\{#([a-z0-9-]+)\}\z/
  @bullet ~r/^\s*[-*+]\s+(.*)$/
  @ordered ~r/^\s*\d+[.)]\s+(.*)$/
  @docs_item ~r/^( *)(?:([-*+])|\d+[.)])\s+(.*)$/
  @divider ~r/^\s*\|?[\s:|-]*-[\s:|-]*\|?\s*$/
  @diagram ~r/\A\{:\s*diagram="([a-z0-9-]+)"\s+alt="([^"]+)"\s*\}\z/

  @type profile :: :answer | :docs

  @type inline ::
          {:text, String.t()}
          | {:code, String.t()}
          | {:strong, [inline()]}
          | {:em, [inline()]}
          | {:link, String.t(), String.t()}
          | {:doc, title :: String.t(), href :: String.t()}
          | {:href, [inline()], String.t()}
          | {:span, [inline()]}

  @typedoc "A list item: its text, and a nested list (`:docs` only) or `[]`."
  @type item :: {[inline()], [block()]}

  @type block ::
          {:heading, 2..6, [inline()], String.t() | nil}
          | {:paragraph, [inline()]}
          | {:pre, String.t()}
          | {:list, :ul | :ol, [item()]}
          | {:table, [[inline()]], [[[inline()]]]}
          | {:note, [block()]}
          | {:standalone, [block()]}
          | {:diagram, name :: String.t(), alt :: String.t()}

  @doc """
  Text as blocks. Pure. Options: `profile` (`:docs`, the default, or
  `:answer`) and `targets`, a map of UUID to drill path for `:answer`.
  """
  @spec parse(text :: String.t(), opts :: keyword()) :: [block()]
  def parse(text, opts \\ []) when is_binary(text) do
    ctx = %{
      profile: Keyword.get(opts, :profile, :docs),
      targets: Keyword.get(opts, :targets, %{})
    }

    text
    |> String.replace("\r\n", "\n")
    |> String.split("\n")
    |> blocks([], ctx)
  end

  defp blocks([], acc, _ctx), do: Enum.reverse(acc)

  defp blocks(["```" <> _fence | rest], acc, ctx), do: fence(rest, acc, ctx)

  defp blocks([line | rest] = lines, acc, %{profile: :docs} = ctx) do
    trimmed = String.trim(line)

    cond do
      String.starts_with?(String.trim_leading(line), "```") ->
        fence(rest, acc, ctx)

      captures = Regex.run(@diagram, trimmed) ->
        [_, name, alt] = captures
        blocks(rest, [{:diagram, name, alt} | acc], ctx)

      trimmed == ":::standalone" ->
        {inner, rest} = Enum.split_while(rest, &(String.trim(&1) != ":::"))
        blocks(Enum.drop(rest, 1), [{:standalone, blocks(inner, [], ctx)} | acc], ctx)

      # The metadata comment is for `Ixway.Docs`, not the reader.
      String.starts_with?(trimmed, "<!--") and String.ends_with?(trimmed, "-->") ->
        blocks(rest, acc, ctx)

      note?(line) ->
        {quoted, rest} = Enum.split_while(lines, &note?/1)

        inner =
          Enum.map(
            quoted,
            &(&1
              |> String.trim_leading()
              |> String.replace_prefix(">", "")
              |> String.replace_prefix(" ", ""))
          )

        blocks(rest, [{:note, blocks(inner, [], ctx)} | acc], ctx)

      true ->
        common(lines, acc, ctx)
    end
  end

  defp blocks(lines, acc, ctx), do: common(lines, acc, ctx)

  defp common([line | rest], acc, ctx) do
    cond do
      String.trim(line) == "" ->
        blocks(rest, acc, ctx)

      captures = Regex.run(@heading, line) ->
        [_, hashes, text] = captures
        blocks(rest, [heading(String.length(hashes), text, ctx) | acc], ctx)

      table?(line, rest) ->
        {block, rest} = table(line, rest, ctx)
        blocks(rest, [block | acc], ctx)

      ctx.profile == :docs and Regex.match?(@docs_item, line) ->
        {block, rest} = docs_list([line | rest], ctx)
        blocks(rest, [block | acc], ctx)

      item = ctx.profile == :answer && list_item(line) ->
        {block, rest} = list(elem(item, 0), [elem(item, 1)], rest, ctx)
        blocks(rest, [block | acc], ctx)

      true ->
        {lines, rest} = Enum.split_while(rest, &plain?(&1, ctx))
        text = Enum.join([line | lines], " ")
        blocks(rest, [{:paragraph, inlines(text, ctx)} | acc], ctx)
    end
  end

  defp fence(rest, acc, ctx) do
    {code, rest} =
      Enum.split_while(rest, &(not (&1 |> String.trim_leading() |> String.starts_with?("```"))))

    blocks(Enum.drop(rest, 1), [{:pre, Enum.join(code, "\n")} | acc], ctx)
  end

  # Ask demotes a model's headings one level, under the page's own; the guide's
  # `##` is the page's second level already, and carries its id.
  defp heading(hashes, text, %{profile: :answer} = ctx),
    do: {:heading, min(hashes + 1, 6), inlines(text, ctx), nil}

  defp heading(hashes, text, ctx) do
    {text, id} =
      case Regex.run(@heading_id, text) do
        [_, title, id] -> {title, id}
        nil -> {text, nil}
      end

    {:heading, min(max(hashes, 2), 6), inlines(text, ctx), id}
  end

  defp note?(line), do: line |> String.trim_leading() |> String.starts_with?(">")

  defp plain?(line, ctx) do
    String.trim(line) != "" and
      not fence_line?(line, ctx) and
      not String.starts_with?(String.trim_leading(line), "|") and
      is_nil(Regex.run(@heading, line)) and
      not item?(line, ctx) and
      not docs_break?(line, ctx)
  end

  # Ask always read only an unindented fence as one.
  defp fence_line?(line, %{profile: :answer}), do: String.starts_with?(line, "```")
  defp fence_line?(line, _ctx), do: line |> String.trim_leading() |> String.starts_with?("```")

  defp item?(line, %{profile: :docs}), do: Regex.match?(@docs_item, line)
  defp item?(line, _ctx), do: list_item(line) != nil

  defp docs_break?(line, %{profile: :docs}) do
    trimmed = String.trim(line)

    note?(line) or String.starts_with?(trimmed, ":::") or String.starts_with?(trimmed, "<!--") or
      String.starts_with?(trimmed, "{: diagram")
  end

  defp docs_break?(_line, _ctx), do: false

  ## Lists

  # `:answer`: a run of items of one kind, whatever their indentation.
  defp list_item(line) do
    cond do
      m = Regex.run(@bullet, line) -> {:ul, Enum.at(m, 1)}
      m = Regex.run(@ordered, line) -> {:ol, Enum.at(m, 1)}
      true -> nil
    end
  end

  defp list(kind, items, lines, ctx) do
    case lines do
      [line | rest] ->
        case list_item(line) do
          {^kind, text} -> list(kind, [text | items], rest, ctx)
          _other -> {finish_list(kind, items, ctx), lines}
        end

      [] ->
        {finish_list(kind, items, ctx), []}
    end
  end

  defp finish_list(kind, items, ctx),
    do: {:list, kind, items |> Enum.reverse() |> Enum.map(&{inlines(&1, ctx), []})}

  # `:docs`: items at the list's own indentation, each with the indented lines
  # after it — a continuation of its text, or a nested list one level down.
  defp docs_list([first | _] = lines, ctx) do
    [_, indent, bullet, _text] = Regex.run(@docs_item, first)
    kind = if bullet == "", do: :ol, else: :ul
    depth = String.length(indent)
    {items, rest} = docs_items(lines, depth, kind, [])

    {{:list, kind, Enum.map(items, &docs_item(&1, ctx))}, rest}
  end

  defp docs_items([line | rest] = lines, depth, kind, acc) do
    case Regex.run(@docs_item, line) do
      [_, indent, bullet, text] when byte_size(indent) == depth ->
        if (bullet == "" and kind == :ol) or (bullet != "" and kind == :ul) do
          {children, rest} = Enum.split_while(rest, &indented?(&1, depth))
          docs_items(rest, depth, kind, [{text, children} | acc])
        else
          {Enum.reverse(acc), lines}
        end

      _other ->
        {Enum.reverse(acc), lines}
    end
  end

  defp docs_items([], _depth, _kind, acc), do: {Enum.reverse(acc), []}

  defp indented?(line, depth) do
    String.trim(line) != "" and
      String.length(line) - String.length(String.trim_leading(line, " ")) > depth
  end

  defp docs_item({text, children}, ctx) do
    {continued, nested} = Enum.split_while(children, &(not Regex.match?(@docs_item, &1)))
    text = Enum.join([text | Enum.map(continued, &String.trim/1)], " ")

    nested =
      case nested do
        [] -> []
        lines -> lines |> Enum.map(&String.trim_leading/1) |> blocks([], ctx)
      end

    {inlines(text, ctx), nested}
  end

  ## Tables

  # A pipe table is a header row followed by a divider; without the divider
  # the line is prose that happens to contain a pipe.
  defp table?(line, [next | _rest]),
    do: String.starts_with?(String.trim_leading(line), "|") and Regex.match?(@divider, next)

  defp table?(_line, []), do: false

  defp table(header, [_divider | rest], ctx) do
    {body, rest} = Enum.split_while(rest, &String.starts_with?(String.trim_leading(&1), "|"))
    {{:table, cells(header, ctx), Enum.map(body, &cells(&1, ctx))}, rest}
  end

  defp cells(line, ctx) do
    line
    |> String.trim()
    |> String.trim_leading("|")
    |> String.trim_trailing("|")
    |> String.split("|")
    |> Enum.map(&inlines(String.trim(&1), ctx))
  end

  ## Inline

  @doc "One line of text as inline nodes. Pure. Takes `parse/2`'s options."
  @spec inlines(text :: String.t(), opts :: keyword() | map()) :: [inline()]
  def inlines(text, opts \\ [])

  def inlines(text, opts) when is_list(opts),
    do:
      inlines(text, %{
        profile: Keyword.get(opts, :profile, :docs),
        targets: Keyword.get(opts, :targets, %{})
      })

  def inlines(text, %{profile: profile} = ctx) do
    pattern = if profile == :answer, do: @answer_inline, else: @docs_inline

    pattern
    |> Regex.split(text, include_captures: true, trim: true)
    |> Enum.map(&inline(&1, ctx))
  end

  defp inline("`" <> _rest = token, ctx) when byte_size(token) > 1 do
    if String.ends_with?(token, "`"),
      do: code(String.slice(token, 1..-2//1), ctx),
      else: {:text, token}
  end

  defp inline("**" <> _rest = token, ctx) do
    if String.ends_with?(token, "**") and byte_size(token) > 4,
      do: {:strong, emphasis_children(String.slice(token, 2..-3//1), ctx)},
      else: {:text, token}
  end

  defp inline("*" <> _rest = token, %{profile: :docs} = ctx) do
    if String.ends_with?(token, "*") and byte_size(token) > 2,
      do: {:em, inlines(String.slice(token, 1..-2//1), ctx)},
      else: {:text, token}
  end

  defp inline("[" <> _rest = token, %{profile: :docs} = ctx) do
    case Regex.run(@link, token) do
      [_, label, href] -> link(inlines(label, ctx), href)
      nil -> {:text, token}
    end
  end

  defp inline("docs:" <> _rest = token, %{profile: :answer} = ctx), do: doc(token, ctx)
  defp inline("setting:" <> _rest = token, %{profile: :answer} = ctx), do: doc(token, ctx)

  defp inline(token, %{profile: :answer, targets: targets}) do
    case Map.get(targets, token) do
      href when is_binary(href) -> {:link, token, href}
      nil -> {:text, token}
    end
  end

  defp inline(token, _ctx), do: {:text, token}

  # A model writes a citation as code as often as not; it is the same claim.
  defp code("docs:" <> _rest = text, %{profile: :answer} = ctx), do: cited_code(text, ctx)
  defp code("setting:" <> _rest = text, %{profile: :answer} = ctx), do: cited_code(text, ctx)
  defp code(text, _ctx), do: {:code, text}

  defp cited_code(text, ctx) do
    case doc(text, ctx) do
      {:text, _text} -> {:code, text}
      doc -> doc
    end
  end

  defp doc(token, %{targets: targets}) do
    case Map.get(targets, token) do
      {title, href} when is_binary(title) and is_binary(href) -> {:doc, title, href}
      _unread -> {:text, token}
    end
  end

  # Ask's bold is literal text; the guide's may hold code or emphasis.
  defp emphasis_children(text, %{profile: :answer}), do: [{:text, text}]
  defp emphasis_children(text, ctx), do: inlines(text, ctx)

  defp link(label, href) do
    cond do
      captures = Regex.run(@guide_link, href) ->
        {:href, label, "/docs/" <> Enum.at(captures, 1) <> (Enum.at(captures, 2) || "")}

      Regex.match?(@anchor, href) ->
        {:href, label, href}

      true ->
        plain(label)
    end
  end

  # A link the guide may not make reads as its label.
  defp plain([single]), do: single
  defp plain(label), do: {:span, label}

  ## Render

  attr :blocks, :list, required: true
  attr :managed, :boolean, default: false, doc: "drop `:::standalone` blocks: a managed install"
  attr :diagrams, :map, default: %{}, doc: "a page's diagram trees by name (`Ixway.Docs`)"

  @doc "Blocks from `parse/2`, drawn in order."
  @spec content(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def content(assigns) do
    ~H"""
    <.block :for={block <- @blocks} block={block} managed={@managed} diagrams={@diagrams} />
    """
  end

  attr :block, :any, required: true
  attr :managed, :boolean, default: false
  attr :diagrams, :map, default: %{}

  defp block(%{block: {:heading, level, _inlines, _id}} = assigns) do
    assigns = assign(assigns, tag: "h#{level}", id: elem(assigns.block, 3))

    ~H"""
    <.dynamic_tag tag_name={@tag} id={@id} class="font-semibold">
      <.inline :for={node <- elem(@block, 2)} node={node} />
    </.dynamic_tag>
    """
  end

  defp block(%{block: {:paragraph, _inlines}} = assigns) do
    ~H"""
    <p class="break-words">
      <.inline :for={node <- elem(@block, 1)} node={node} />
    </p>
    """
  end

  defp block(%{block: {:pre, _code}} = assigns) do
    ~H"""
    <pre class="min-w-0 overflow-x-auto rounded bg-base-200 p-2 font-mono text-xs">{elem(@block, 1)}</pre>
    """
  end

  defp block(%{block: {:list, kind, _items}} = assigns) do
    assigns = assign(assigns, :tag, Atom.to_string(kind))

    ~H"""
    <.dynamic_tag
      tag_name={@tag}
      class={["ml-5 flex flex-col gap-1", @tag == "ul" && "list-disc", @tag == "ol" && "list-decimal"]}
    >
      <li :for={{inlines, nested} <- elem(@block, 2)}>
        <.inline :for={node <- inlines} node={node} />
        <.block :for={child <- nested} block={child} managed={@managed} diagrams={@diagrams} />
      </li>
    </.dynamic_tag>
    """
  end

  defp block(%{block: {:table, _header, _rows}} = assigns) do
    ~H"""
    <div class="min-w-0 overflow-x-auto">
      <%!-- sort: none — a table the text wrote, read in its own order --%>
      <%!-- drill: none — the text's own table, not a query result: it has no row entity to open. In an answer its cells still drill individually, through `inline/1`, wherever they name an id a query returned. --%>
      <table class="table table-zebra table-sm">
        <thead>
          <tr>
            <th :for={cell <- elem(@block, 1)}>
              <.inline :for={node <- cell} node={node} />
            </th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- elem(@block, 2)}>
            <td :for={cell <- row}>
              <.inline :for={node <- cell} node={node} />
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp block(%{block: {:note, _blocks}} = assigns) do
    ~H"""
    <aside class="border-l-2 border-base-300 pl-3 text-muted">
      <.block
        :for={child <- elem(@block, 1)}
        block={child}
        managed={@managed}
        diagrams={@diagrams}
      />
    </aside>
    """
  end

  defp block(%{block: {:standalone, _blocks}, managed: true} = assigns), do: ~H""

  defp block(%{block: {:diagram, name, alt}} = assigns) do
    assigns =
      assign(assigns,
        name: name,
        svg: Map.get(assigns.diagrams, name) |> svg(alt)
      )

    ~H"""
    <figure :if={@svg} id={"diagram-#{@name}"} class="ix-diagram">{@svg}</figure>
    <p :if={!@svg} id={"diagram-#{@name}"} class="text-muted">{elem(@block, 2)}</p>
    """
  end

  defp block(%{block: {:standalone, _blocks}} = assigns) do
    ~H"""
    <.block
      :for={child <- elem(@block, 1)}
      block={child}
      managed={@managed}
      diagrams={@diagrams}
    />
    """
  end

  # The tree holds only what `Ixway.Docs.Diagram` allows; the root gains its
  # natural size and its alt text as an accessible name.
  defp svg(nil, _alt), do: nil

  defp svg({"svg", attrs, children}, alt) do
    [_x, _y, width, height] =
      attrs |> List.keyfind("viewBox", 0) |> elem(1) |> String.split(~r/[\s,]+/, trim: true)

    size =
      for {key, value} <- [{"width", width}, {"height", height}],
          !List.keymember?(attrs, key, 0),
          do: {key, value}

    root = attrs ++ size ++ [{"role", "img"}, {"aria-label", alt}]
    {:safe, svg_markup({"svg", root, children})}
  end

  defp svg_markup({name, attrs, children}) do
    {:safe, attributes} = Phoenix.HTML.attributes_escape(attrs)
    ["<", name, attributes, ">", Enum.map(children, &svg_markup/1), "</", name, ">"]
  end

  defp svg_markup(text) when is_binary(text), do: text |> Phoenix.HTML.html_escape() |> elem(1)

  attr :node, :any, required: true

  defp inline(%{node: {:text, _text}} = assigns) do
    ~H"{elem(@node, 1)}"
  end

  defp inline(%{node: {:code, _code}} = assigns) do
    ~H"""
    <code class="rounded bg-base-200 px-1 font-mono text-xs">{elem(@node, 1)}</code>
    """
  end

  defp inline(%{node: {:strong, _children}} = assigns) do
    ~H"""
    <strong><.inline :for={child <- elem(@node, 1)} node={child} /></strong>
    """
  end

  defp inline(%{node: {:em, _children}} = assigns) do
    ~H"""
    <em><.inline :for={child <- elem(@node, 1)} node={child} /></em>
    """
  end

  defp inline(%{node: {:span, _children}} = assigns) do
    ~H"""
    <.inline :for={child <- elem(@node, 1)} node={child} />
    """
  end

  defp inline(%{node: {:href, _label, _href}} = assigns) do
    ~H"""
    <.link href={elem(@node, 2)} class="link link-primary"><.inline
      :for={child <- elem(@node, 1)}
      node={child}
    /></.link>
    """
  end

  # In-app, so a citation opened from Ask's drawer keeps the drawer.
  defp inline(%{node: {:doc, _title, _href}} = assigns) do
    ~H"""
    <.link navigate={elem(@node, 2)} class="link link-primary">{elem(@node, 1)}</.link>
    """
  end

  defp inline(%{node: {:link, _id, _href}} = assigns) do
    ~H"""
    <.link
      navigate={elem(@node, 2)}
      class="link link-primary font-mono text-xs"
      title={elem(@node, 1)}
    >
      {String.slice(elem(@node, 1), 0, 8)}
    </.link>
    """
  end
end
