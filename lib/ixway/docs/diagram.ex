defmodule Ixway.Docs.Diagram do
  @moduledoc """
  Reads one guide diagram, an SVG file under `docs/configure/diagrams/`, into
  a tree the renderer draws (`IxwayWeb.Markdown`).

  It runs at compile time beside `Ixway.Docs.Parser` and, like it, depends on
  nothing but the standard library. The grammar is deliberately small, so a
  diagram cannot carry a colour, a font size, a script or a link of its own:

    * Elements: `svg`, `g`, `rect`, `circle`, `line`, `path`, `polyline`,
      `polygon`, `text`, `tspan` and `title`. Comments are dropped.
    * Attributes: geometry, `class`, `transform`, `text-anchor`,
      `dominant-baseline`, `stroke-width`, `stroke-dasharray`, and `fill` or
      `stroke` only as `none` or `currentColor`.
    * The root is an `svg` with a `viewBox` no wider than #{360} units, so it
      reads at phone width without scaling its text.

  Colour and type come from the theme through the `d-*` classes of the
  `GuideDiagram` design card (`design/telemetry/components/GuideDiagram/`),
  so one file reads in both themes. Anything else raises a `CompileError`
  naming the file.
  """

  @max_width 360

  @elements ~w(svg g rect circle line path polyline polygon text tspan title)
  @attributes ~w(viewBox xmlns class x y x1 y1 x2 y2 cx cy r rx ry width height d points transform
                 text-anchor dominant-baseline stroke-width stroke-dasharray dx dy)
  @paints ~w(fill stroke)

  @token ~r/<!--.*?-->|<\/([a-zA-Z]+)\s*>|<([a-zA-Z]+)((?:\s+[a-zA-Z][a-zA-Z0-9:-]*\s*=\s*"[^"]*")*)\s*(\/?)>|[^<]+|</s
  @attribute ~r/([a-zA-Z][a-zA-Z0-9:-]*)\s*=\s*"([^"]*)"/
  @entity ~r/&(amp|lt|gt|quot|apos|#39);/
  @view_box ~r/\A\s*-?[\d.]+[\s,]+-?[\d.]+[\s,]+([\d.]+)[\s,]+([\d.]+)\s*\z/

  @typedoc "An element: its name, its attributes in source order, and its children."
  @type tree :: {String.t(), [{String.t(), String.t()}], [tree() | String.t()]}

  @doc """
  Parse the SVG at `path`. Every error is raised at `file` and `line`, the
  page line that draws it, naming the diagram file.
  """
  @spec read!(path :: Path.t(), file :: Path.t(), line :: pos_integer()) :: tree()
  # The path is built from a page's own directory and a kebab-case name the
  # parser checked; no request supplies one.
  # sobelow_skip ["Traversal.FileModule"]
  def read!(path, file, line) do
    name = Path.join(path |> Path.dirname() |> Path.basename(), Path.basename(path))

    case File.read(path) do
      {:ok, source} ->
        try do
          parse!(source, path)
        rescue
          error in CompileError -> fail(file, line, "#{name}: #{error.description}")
        end

      {:error, _reason} ->
        fail(file, line, "diagram file #{name} does not exist")
    end
  end

  @doc "Parse SVG `source`; `file` names it in errors."
  @spec parse!(source :: String.t(), file :: Path.t()) :: tree()
  def parse!(source, file) do
    root =
      @token
      |> Regex.scan(source)
      |> Enum.reduce([{:root, [], []}], &token(&1, &2, file))
      |> close_root(file)

    check_root!(root, file)
  end

  defp token(["<!--" <> _comment], stack, _file), do: stack

  defp token(
         [_whole, closing],
         [{name, attrs, children}, {parent, pattrs, siblings} | rest],
         file
       )
       when closing != "" do
    if closing == name,
      do: [{parent, pattrs, [{name, attrs, Enum.reverse(children)} | siblings]} | rest],
      else: fail(file, 1, "`</#{closing}>` closes `<#{name}>`")
  end

  defp token([_whole, "", name, raw_attrs, self_closing], stack, file) do
    unless name in @elements, do: fail(file, 1, "element `<#{name}>` is not allowed in a diagram")
    attrs = attributes!(name, raw_attrs, file)

    case {self_closing, stack} do
      {"/", [{parent, pattrs, siblings} | rest]} ->
        [{parent, pattrs, [{name, attrs, []} | siblings]} | rest]

      {"", stack} ->
        [{name, attrs, []} | stack]
    end
  end

  defp token([text], [{name, attrs, children} | rest], file) do
    cond do
      String.trim(text) == "" ->
        [{name, attrs, children} | rest]

      String.starts_with?(text, "<") ->
        fail(file, 1, "unreadable markup near `#{String.slice(text, 0, 40)}`")

      name == :root ->
        fail(file, 1, "text outside the `<svg>` element")

      true ->
        [{name, attrs, [decode!(String.trim(text), file) | children]} | rest]
    end
  end

  defp token(_other, _stack, file), do: fail(file, 1, "unreadable markup")

  defp close_root([{:root, [], [root]}], _file), do: root
  defp close_root([{:root, [], _}], file), do: fail(file, 1, "a diagram is one `<svg>` element")
  defp close_root([{name, _, _} | _], file), do: fail(file, 1, "`<#{name}>` is never closed")

  defp check_root!({"svg", attrs, _children} = root, file) do
    case List.keyfind(attrs, "viewBox", 0) do
      {"viewBox", box} -> check_width!(Regex.run(@view_box, box), box, file)
      nil -> fail(file, 1, "the `<svg>` needs a viewBox")
    end

    root
  end

  defp check_root!(_root, file), do: fail(file, 1, "a diagram's root element is `<svg>`")

  defp check_width!([_, width, _height], _box, file) do
    if String.to_float(normalize(width)) > @max_width,
      do: fail(file, 1, "the viewBox is wider than #{@max_width}, too wide for a phone")
  end

  defp check_width!(nil, box, file),
    do: fail(file, 1, "the viewBox `#{box}` is not four numbers")

  defp normalize(number), do: if(String.contains?(number, "."), do: number, else: number <> ".0")

  defp attributes!(element, raw, file) do
    for [_, name, value] <- Regex.scan(@attribute, raw) do
      value = decode!(value, file)

      cond do
        name in @attributes ->
          {name, value}

        name in @paints and value in ["none", "currentColor"] ->
          {name, value}

        name in @paints ->
          fail(
            file,
            1,
            "`#{name}=\"#{value}\"` on `<#{element}>`: colour comes from a d-* class, " <>
              "so the diagram reads in both themes"
          )

        true ->
          fail(file, 1, "attribute `#{name}` on `<#{element}>` is not allowed in a diagram")
      end
    end
  end

  defp decode!(text, file) do
    if String.contains?(Regex.replace(@entity, text, ""), "&"),
      do: fail(file, 1, "only &amp; &lt; &gt; &quot; and &apos; may be escaped in a diagram")

    Regex.replace(@entity, text, fn
      _, "amp" -> "&"
      _, "lt" -> "<"
      _, "gt" -> ">"
      _, "quot" -> "\""
      _, _apos -> "'"
    end)
  end

  @doc "Every `text` and `tspan` string in the tree, in order: what the diagram says."
  @spec text(tree :: tree()) :: [String.t()]
  def text({_name, _attrs, children}), do: Enum.flat_map(children, &text/1)
  def text(string) when is_binary(string), do: [string]

  defp fail(file, line, description),
    do: raise(CompileError, file: file, line: line, description: description)
end
