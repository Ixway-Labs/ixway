defmodule IxwayWeb.AskAnswer do
  @moduledoc """
  What `/ask` renders an answer *as* (ADR-0069, ADR-0064).

  The loop hands the page a blob of model-written Markdown. Two things
  have to happen to it before a reader sees it, and neither may be done
  by trusting the model.

  ## Ids link only when a query returned them

  An answer that names a session is a dead end unless the reader can open
  it, so `targets/2` walks what actually executed — every result row's
  `id`, `session`, `turn`, `request`, `output` and `principal` cell, plus
  the id of each successful `get_session` — and builds the one map of
  UUID to `IxwayWeb.Drill` path. `answer/1` links a UUID **only** if it
  is in that map. A UUID the model invented has no entry and renders as
  plain text: a link is a claim that the thing exists, and this is the
  same rule the citation contract states for numbers. A turn is a drill
  into its own session, so a turn with no session on its row links
  nowhere rather than to a guess.

  ## A doc section links only when Ask read it

  The model cites the configuration guide as `docs:<section-id>`. That
  token links, rendered as the section's title and opening it in-app
  (`Ixway.Docs.url/1`), **only** if a successful `read_docs` returned that
  section in this question: the same map carries it, under the token. A
  section the model names without having read it stays the text it wrote —
  a citation of a source nobody read is the invented UUID again.

  A setting is cited as `setting:<key>` and links to its row on Configure,
  labelled with the setting's name, **only** if a successful `get_settings`
  in this question returned that key: a value the asker could not see was
  never returned, so its citation stays text.

  ## Nothing the model writes is HTML

  `blocks/2` is `IxwayWeb.Markdown`'s `:answer` grammar — headings,
  paragraphs, fenced code, bullet and numbered lists, pipe tables, and
  inline code, bold and links — parsed into data and rendered through HEEx,
  which escapes every interpolation. There is no `raw/1` on this path and no
  Markdown dependency; a `<script>` in an answer is characters on a page.
  Model headings are demoted one level so they nest under the page's own.

  Anything the grammar does not cover survives as the text it was.
  """

  use IxwayWeb, :html

  import IxwayWeb.DashboardComponents, only: [short_id: 1]

  alias Ixway.Docs
  alias Ixway.Operator.Settings
  alias Ixway.Query.Presenter.Result
  alias IxwayWeb.{Charts, DataTable, Drill, Markdown}
  alias IxwayWeb.Configure.Search

  @uuid ~r/\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b/
  # The id columns a drill knows how to land on. `turn` needs the row's
  # session as well, so it is resolved with the row rather than alone.
  @by_name %{
    "session" => :session,
    "request" => :request,
    "output" => :output,
    "principal" => :principal,
    "turn" => :turn
  }

  # What an entity's own `id` column names.
  @by_entity %{
    sessions: :session,
    requests: :request,
    outputs: :output,
    turns: :turn,
    principals: :principal
  }

  @type block :: Markdown.block()
  @type inline :: Markdown.inline()

  @doc """
  Every UUID an executed tool actually returned, mapped to where it
  drills, and every `docs:<id>` a successful `read_docs` returned, mapped
  to the section's title and in-app address. A UUID absent from this map is
  a UUID no query produced; a section absent from it is one Ask never read.

  `ctx` is the asker's `IxwayWeb.Drill` context. With a `reader`, an id or a
  setting whose page would refuse the asker is left out, so it renders as
  plain text (`admitted` names the sessions, requests and outputs whose pages
  admit them: `refs/2` lists what to ask `AccessPolicy.admitted_details/2`).
  """
  @spec targets(
          tool_calls :: [map()],
          results :: %{optional(String.t()) => Result.t()},
          ctx :: Drill.ctx()
        ) ::
          %{optional(String.t()) => String.t() | {title :: String.t(), href :: String.t()}}
  def targets(tool_calls, results, ctx \\ %{}) do
    tool_calls
    |> found(results)
    |> Enum.reduce(%{}, fn
      {key, {title, href}}, acc when is_binary(title) ->
        if Drill.opens?(href, ctx[:reader]), do: Map.put(acc, key, {title, href}), else: acc

      {key, target}, acc ->
        case Drill.to(target, ctx) do
          nil -> acc
          href -> Map.put(acc, key, href)
        end
    end)
  end

  @doc """
  The sessions, requests and outputs `targets/3` would link, as refs for
  `IxwayWeb.AccessPolicy.admitted_details/2`.
  """
  @spec refs(tool_calls :: [map()], results :: %{optional(String.t()) => Result.t()}) :: [
          {:session | :request | :output, String.t()}
        ]
  def refs(tool_calls, results) do
    for {_key, target} <- found(tool_calls, results),
        kind = elem(target, 0),
        kind in [:session, :request, :output],
        uniq: true,
        do: {kind, elem(target, 1)}
  end

  # Every id an executed tool returned, with the drill it names, and every
  # docs section and setting, with its title and address.
  defp found(tool_calls, results) do
    results
    |> Enum.reduce(%{}, fn {_id, result}, acc -> from_result(acc, result) end)
    |> then(&Enum.reduce(tool_calls, &1, fn call, acc -> from_call(acc, call) end))
  end

  # A session `get_session` answered for exists — the fixed spec returned
  # its row — even though the page keeps no table for it.
  defp from_call(acc, %{name: "get_session", ok: true, args: %{"session_id" => id}}),
    do: put_target(acc, id, {:session, id})

  defp from_call(acc, %{name: "read_docs", ok: true, args: %{"section" => id}}) do
    case Docs.section(id) do
      nil -> acc
      section -> Map.put(acc, "docs:" <> section.id, {section.title, Docs.url(section)})
    end
  end

  defp from_call(acc, %{name: "get_settings", ok: true, keys: keys}) when is_list(keys) do
    definitions = Map.new(Settings.definitions(), &{&1.key, &1})

    for key <- keys, definition = definitions[key], reduce: acc do
      acc ->
        Map.put(acc, "setting:" <> key, {definition.label, Search.destination(definition)})
    end
  end

  defp from_call(acc, _call), do: acc

  defp from_result(acc, %Result{entity: entity, columns: columns, rows: rows}) do
    names = Enum.map(columns, & &1.name)

    Enum.reduce(rows, acc, fn row, acc ->
      Enum.reduce(names, acc, fn name, acc ->
        put_target(acc, row[name], target(name, row[name], row, entity))
      end)
    end)
  end

  defp from_result(acc, _not_a_result), do: acc

  defp target("id", value, row, entity), do: entity_target(@by_entity[entity], value, row)

  defp target(name, value, row, _entity),
    do: entity_target(Map.get(@by_name, name), value, row)

  defp entity_target(:session, id, _row), do: {:session, id}
  defp entity_target(:request, id, _row), do: {:request, id}
  defp entity_target(:output, id, _row), do: {:output, id}
  defp entity_target(:principal, id, _row), do: {:principal, id}

  # A turn's page is its session's timeline. Without the session on the
  # row there is no page to open, so there is no link.
  defp entity_target(:turn, id, row) do
    case row["session"] do
      session when is_binary(session) -> {:session, session, turn: id}
      _absent -> nil
    end
  end

  defp entity_target(_unknown, _id, _row), do: nil

  defp put_target(acc, value, target) when is_binary(value) and not is_nil(target) do
    if uuid?(value) and not Map.has_key?(acc, value) and Drill.to(target) != nil,
      do: Map.put(acc, value, target),
      else: acc
  end

  defp put_target(acc, _value, _target), do: acc

  defp uuid?(value), do: Regex.match?(~r/\A#{Regex.source(@uuid)}\z/, value)

  @doc """
  The model's text as blocks: `IxwayWeb.Markdown`'s `:answer` grammar. Pure;
  `answer/1` renders what this returns.
  """
  @spec blocks(text :: String.t(), targets :: map()) :: [block()]
  def blocks(text, targets \\ %{}) when is_binary(text),
    do: Markdown.parse(text, profile: :answer, targets: targets)

  @doc "One line of model text as inline nodes. Pure."
  @spec inlines(text :: String.t(), targets :: map()) :: [inline()]
  def inlines(text, targets \\ %{}),
    do: Markdown.inlines(text, profile: :answer, targets: targets)

  ## Render

  attr :id, :string, required: true
  attr :text, :string, required: true
  attr :targets, :map, default: %{}
  attr :class, :any, default: nil

  @doc """
  The answer: bounded Markdown, escaped, with every id a query returned
  linked to its page.
  """
  @spec answer(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def answer(assigns) do
    assigns = assign(assigns, :blocks, blocks(assigns.text, assigns.targets))

    ~H"""
    <div id={@id} class={["flex min-w-0 flex-col gap-2 text-sm", @class]}>
      <Markdown.content blocks={@blocks} />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :columns, :list, required: true
  attr :rows, :list, required: true
  attr :targets, :map, default: %{}

  @doc """
  A result's rows, with every id cell a query returned linked to its own
  page and every other cell formatted by its unit.

  `IxwayWeb.Charts.table/1` draws one drill per *row*; an answer's tables
  are read id by id, so this is that table with the identity cells made
  anchors — the same rule ADR-0064 states for the dashboards. The row opens
  its first id cell that has a target, and the first cell is the anchor.
  """
  @spec result_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def result_table(assigns) do
    %{columns: columns, targets: targets} = assigns

    assigns =
      assign(assigns,
        table_rows:
          Enum.map(Enum.with_index(assigns.rows), fn {row, index} -> %{row: row, index: index} end),
        row_drill: fn item -> row_target(item.row, columns, targets) end,
        first: List.first(columns)
      )

    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id={@id}
      rows={@table_rows}
      row_id={& &1.index}
      row_drill={@row_drill}
      label="Returned rows"
    >
      <:col
        :let={item}
        :for={column <- @columns}
        field={column.name}
        sort={fn item -> DataTable.query_value(item.row[column.name], column.type) end}
        label={Map.get(column, :label, column.name)}
        align={if column.kind == :measure, do: "right"}
        class={Charts.cell_class(column)}
      >
        <span title={column.type == :prose && item.row[column.name]}>
          <%= if drillable?(item.row[column.name], @targets) do %>
            <%!-- The first cell is already the row's anchor; its chip nests no second link. --%>
            <.short_id
              value={item.row[column.name]}
              href={if column != @first, do: @targets[item.row[column.name]]}
            />
          <% else %>
            {Charts.cell(item.row[column.name], column)}
          <% end %>
        </span>
      </:col>
    </.live_component>
    """
  end

  # The row's drill is its first id cell that has somewhere to go.
  defp row_target(row, columns, targets) do
    Enum.find_value(columns, fn col ->
      drillable?(row[col.name], targets) && targets[row[col.name]]
    end)
  end

  # An id cell is a chip either way; the target only decides whether it is
  # an anchor. A uuid no query returned is still a uuid, not a number.
  defp drillable?(value, _targets) when not is_binary(value), do: false
  defp drillable?(value, _targets), do: uuid?(value)
end
