defmodule Ixway.Query.Filter do
  @moduledoc """
  The one filter representation every dashboard, drill link, and later the
  query planner agree on.

  A filter is an `entity` from `Ixway.Query.Model`, an optional `time_range`,
  a `where` tree, and an `invalid` list of what the caller asked for that
  could not be honoured. It is a plain struct with no Ecto in it: the SQL
  side is `Ixway.Query.Filter.Ecto.apply/3`, the URL side is
  `IxwayWeb.Filters`, and `matches?/2` is the in-memory mirror both are held
  to agree with.

  ## The tree

      tree :: {:and, [tree]} | {:or, [tree]} | {:not, tree} | leaf
      leaf  :: {field :: atom(), op :: atom(), value :: term()}

  Operators: `#{Enum.join(~w(eq neq in nin gt gte lt lte between contains starts_with exists), " ")}`.
  `in`/`nin` take a list, `between` a `{min, max}` pair, `exists` a boolean
  (`true` = not null), `contains`/`starts_with` a string matched
  case-insensitively. A `{:not, leaf}` is folded into the leaf's negation
  (`eq` ↔ `neq`, `in` ↔ `nin`, `exists true` ↔ `exists false`) where one
  exists, so the conjunctive subset the URL can carry stays flat.

  A dashboard URL only ever produces the conjunctive subset — a top-level
  `and` of leaves; `or` and nested `not` exist for the query program and are
  applied faithfully when they arrive.

  ## Time range

      %{window: window() | nil, from: DateTime.t() | nil, to: DateTime.t() | nil}

  A `window` is relative and resolved at read time (`time_bounds/2`); `from`/
  `to` are absolute. `:all` is an explicit "no bound", distinct from a
  missing range so a page's default can be overridden by a link.

  Windows come in two kinds and a name says which (ADR-0080). A **rolling**
  window — `:hour`, `:day`, `:week`, `:month`, `:quarter`, `:year` — subtracts
  a duration from `now` and never closes. A **calendar** window is anchored to
  a UTC boundary: `:today`, `:this_week` (ISO Monday) and `:this_month` open
  on theirs and stay open at the top, while `:yesterday`, `:last_week` and
  `:last_month` name a period that has ended and so close on the next one.
  Those three are the only ranges that are relative *and* bounded above, and
  `time_bounds/2` is where that shows up: a reader that assumed a `window`
  always means `{start, nil}` is wrong about them. UTC only — there is no
  time-zone setting, deliberately.

  ## Never raises, never drops

  `parse/2` turns any map into a filter. Anything it cannot use — an
  unknown field, an operator the field does not accept, a value that will
  not cast — lands in `invalid` as `%{param, raw, reason}` and is rendered
  as an ignored chip (R5), never dropped silently. `validate/2` does the
  same to clauses on fields a page did not allow.

  ## Null and missing values in `matches?/2`

  `matches?/2` follows SQL for a value that is present and `nil`: no
  comparison holds, `exists false` does, and `nin`/`neq` exclude the row
  exactly as `NOT IN` does. A row that does not carry the field at all is
  different: it cannot be shown to match a positive clause, so it does not,
  and it cannot be shown to violate a negative one, so it is not excluded.
  That second half is what keeps a rolling deploy honest — a peer on an
  older build broadcasts no `request_class`, and "unknown" must read as
  "not extraction" rather than hide a conversation (`IxwayWeb.SessionLive.Index`).
  """

  alias Ixway.Query.Model

  @ops ~w(eq neq in nin gt gte lt lte between contains starts_with exists)a
  @rolling ~w(hour day week month quarter year all)a
  @calendar ~w(today yesterday this_week last_week this_month last_month)a
  @windows @rolling ++ @calendar
  @negated %{eq: :neq, neq: :eq, in: :nin, nin: :in}

  @type op ::
          :eq
          | :neq
          | :in
          | :nin
          | :gt
          | :gte
          | :lt
          | :lte
          | :between
          | :contains
          | :starts_with
          | :exists
  @type window ::
          :hour
          | :day
          | :week
          | :month
          | :quarter
          | :year
          | :all
          | :today
          | :yesterday
          | :this_week
          | :last_week
          | :this_month
          | :last_month
  @type leaf :: {field :: atom(), op(), value :: term()}
  @type tree :: {:and, [tree()]} | {:or, [tree()]} | {:not, tree()} | leaf()
  @type time_range :: %{window: window() | nil, from: DateTime.t() | nil, to: DateTime.t() | nil}
  @type invalid :: %{param: String.t(), raw: term(), reason: atom()}

  @type t :: %__MODULE__{
          entity: Model.entity() | nil,
          time_range: time_range() | nil,
          where: tree() | nil,
          invalid: [invalid()]
        }

  defstruct entity: nil, time_range: nil, where: nil, invalid: []

  @doc "Every operator a leaf may carry."
  @spec ops() :: [op()]
  def ops, do: @ops

  @doc "Every relative window preset."
  @spec windows() :: [window()]
  def windows, do: @windows

  @doc "The windows anchored to a UTC calendar boundary rather than to `now`."
  @spec calendar_windows() :: [window()]
  def calendar_windows, do: @calendar

  @doc "An empty filter over one entity."
  @spec new(entity :: Model.entity()) :: t()
  def new(entity), do: %__MODULE__{entity: entity}

  @doc "Whether the filter narrows nothing: no clauses and no time range."
  @spec empty?(filter :: t()) :: boolean()
  def empty?(%__MODULE__{where: nil, time_range: nil}), do: true
  def empty?(%__MODULE__{}), do: false

  ## Parsing

  @doc """
  Reads a filter out of a plain map, the shape `to_map/1` writes and the
  query program's clients emit:

      %{"time_range" => %{"window" => "week"},
        "where" => %{"and" => [%{"model" => %{"in" => ["a", "b"]}},
                                %{"not" => %{"request_class" => %{"eq" => "ixway_extraction"}}}]}}

  String or atom keys. Never raises: what cannot be read lands in `invalid`.
  `opts[:entity]` names the vocabulary (required); `opts[:fields]` restricts
  it to a page's allowlist as `validate/2` would.
  """
  @spec parse(map :: map(), opts :: keyword()) :: t()
  def parse(map, opts) when is_map(map) do
    entity = Keyword.fetch!(opts, :entity)
    {range, invalid_range} = parse_time_range(get(map, "time_range"))
    {where, invalid_where} = parse_node(get(map, "where"), entity, "where")

    filter = %__MODULE__{
      entity: entity,
      time_range: range,
      where: where,
      invalid: invalid_range ++ invalid_where
    }

    case Keyword.get(opts, :fields) do
      nil -> filter
      fields -> validate(filter, fields)
    end
  end

  def parse(other, opts) do
    %__MODULE__{
      entity: Keyword.fetch!(opts, :entity),
      invalid: [%{param: "filter", raw: other, reason: :not_a_map}]
    }
  end

  defp parse_time_range(nil), do: {nil, []}

  defp parse_time_range(%{} = map) do
    window = get(map, "window")
    from = get(map, "from")
    to = get(map, "to")

    cond do
      is_nil(window) and is_nil(from) and is_nil(to) ->
        {nil, []}

      not is_nil(window) ->
        case cast_window(window) do
          {:ok, preset} -> {%{window: preset, from: nil, to: nil}, []}
          :error -> {nil, [%{param: "time_range.window", raw: window, reason: :unknown_window}]}
        end

      true ->
        with {:ok, from} <- cast_timestamp(from),
             {:ok, to} <- cast_timestamp(to) do
          {%{window: nil, from: from, to: to}, []}
        else
          :error ->
            {nil, [%{param: "time_range", raw: %{from: from, to: to}, reason: :invalid_value}]}
        end
    end
  end

  defp parse_time_range(other),
    do: {nil, [%{param: "time_range", raw: other, reason: :invalid_value}]}

  @doc "Casts a window name to its preset, `:error` when it is not one."
  @spec cast_window(term()) :: {:ok, window()} | :error
  def cast_window(window) when window in @windows, do: {:ok, window}

  def cast_window(window) when is_binary(window) do
    case Enum.find(@windows, &(Atom.to_string(&1) == window)) do
      nil -> :error
      preset -> {:ok, preset}
    end
  end

  def cast_window(_other), do: :error

  defp parse_node(nil, _entity, _path), do: {nil, []}

  defp parse_node(list, entity, path) when is_list(list) do
    parse_node(%{"and" => list}, entity, path)
  end

  defp parse_node(%{} = map, entity, path) when map_size(map) == 1 do
    [{key, body}] = Map.to_list(map)

    case to_string(key) do
      "and" -> parse_branch(:and, body, entity, path <> ".and")
      "or" -> parse_branch(:or, body, entity, path <> ".or")
      "not" -> parse_not(body, entity, path <> ".not")
      field -> parse_leaf(field, body, entity, path <> "." <> field)
    end
  end

  defp parse_node(%{} = map, entity, path) do
    # Several fields in one map read as their conjunction — the compact
    # form a hand-written query naturally takes.
    {nodes, invalid} =
      map
      |> Enum.map(fn {key, body} -> parse_node(%{key => body}, entity, path) end)
      |> Enum.unzip()

    {conjoin(:and, Enum.reject(nodes, &is_nil/1)), List.flatten(invalid)}
  end

  defp parse_node(other, _entity, path),
    do: {nil, [%{param: path, raw: other, reason: :invalid_value}]}

  defp parse_branch(kind, children, entity, path) when is_list(children) do
    {nodes, invalid} =
      children
      |> Enum.with_index()
      |> Enum.map(fn {child, i} -> parse_node(child, entity, "#{path}[#{i}]") end)
      |> Enum.unzip()

    {conjoin(kind, Enum.reject(nodes, &is_nil/1)), List.flatten(invalid)}
  end

  defp parse_branch(_kind, other, _entity, path),
    do: {nil, [%{param: path, raw: other, reason: :invalid_value}]}

  defp parse_not(body, entity, path) do
    case parse_node(body, entity, path) do
      {nil, invalid} -> {nil, invalid}
      {node, invalid} -> {negate(node), invalid}
    end
  end

  defp parse_leaf(name, %{} = body, entity, path) when map_size(body) == 1 do
    [{op, raw}] = Map.to_list(body)

    with {:ok, field} <- fetch_field(entity, name),
         {:ok, op} <- cast_op(op, field),
         {:ok, value} <- cast_value(field, op, raw) do
      {{field.name, op, value}, []}
    else
      {:error, reason} -> {nil, [%{param: path, raw: body, reason: reason}]}
    end
  end

  # A bare scalar reads as equality; a bare list as any-of.
  defp parse_leaf(name, raw, entity, path) when is_list(raw),
    do: parse_leaf(name, %{"in" => raw}, entity, path)

  defp parse_leaf(name, raw, entity, path) when not is_map(raw),
    do: parse_leaf(name, %{"eq" => raw}, entity, path)

  defp parse_leaf(_name, other, _entity, path),
    do: {nil, [%{param: path, raw: other, reason: :invalid_value}]}

  # The entity's own field, or one reached through a traversable join
  # (`session.user`) — `Ixway.Query.Model.resolve_field/2` is the allowlist
  # either way, and the only source of a dotted atom.
  defp fetch_field(entity, name) when is_binary(name) do
    case Model.resolve_field(entity, name) do
      nil -> {:error, :unknown_field}
      field -> {:ok, field}
    end
  end

  defp cast_op(op, field) do
    op = if is_binary(op), do: Enum.find(@ops, &(Atom.to_string(&1) == op)), else: op

    cond do
      is_nil(op) or op not in @ops -> {:error, :unknown_op}
      op not in field.ops -> {:error, :op_not_allowed}
      true -> {:ok, op}
    end
  end

  @doc """
  Casts a raw value for one field and operator: a list for `in`/`nin`, a
  `{min, max}` pair (either side may be nil) for `between`, a boolean for
  `exists`, otherwise one value of the field's type. `{:error, :invalid_value}`
  when it will not cast.
  """
  @spec cast_value(field :: Model.Field.t(), op :: op(), raw :: term()) ::
          {:ok, term()} | {:error, :invalid_value}
  def cast_value(_field, :exists, raw) when is_boolean(raw), do: {:ok, raw}
  def cast_value(_field, :exists, "true"), do: {:ok, true}
  def cast_value(_field, :exists, "false"), do: {:ok, false}
  def cast_value(_field, :exists, _raw), do: {:error, :invalid_value}

  def cast_value(field, op, raw) when op in [:in, :nin] do
    raw
    |> List.wrap()
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case cast_scalar(field.type, item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        :error -> {:halt, {:error, :invalid_value}}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  def cast_value(field, :between, {min, max}), do: cast_pair(field, min, max)
  def cast_value(field, :between, [min, max]), do: cast_pair(field, min, max)
  def cast_value(field, :between, %{} = m), do: cast_pair(field, get(m, "min"), get(m, "max"))
  def cast_value(_field, :between, _raw), do: {:error, :invalid_value}

  def cast_value(_field, op, raw) when op in [:contains, :starts_with] and is_binary(raw),
    do: {:ok, raw}

  def cast_value(_field, op, _raw) when op in [:contains, :starts_with],
    do: {:error, :invalid_value}

  def cast_value(field, _op, raw) do
    case cast_scalar(field.type, raw) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, :invalid_value}
    end
  end

  defp cast_pair(_field, nil, nil), do: {:error, :invalid_value}

  defp cast_pair(field, min, max) do
    with {:ok, min} <- cast_optional(field, min),
         {:ok, max} <- cast_optional(field, max) do
      {:ok, {min, max}}
    end
  end

  defp cast_optional(_field, nil), do: {:ok, nil}

  defp cast_optional(field, raw) do
    case cast_scalar(field.type, raw) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, :invalid_value}
    end
  end

  @doc "Casts one scalar of a field type. Strings are accepted for every type."
  @spec cast_scalar(type :: Model.Field.type(), raw :: term()) :: {:ok, term()} | :error
  def cast_scalar(type, raw) when type in [:string, :enum, :prose, :uuid] and is_binary(raw),
    do: {:ok, raw}

  def cast_scalar(:integer, raw) when is_integer(raw), do: {:ok, raw}

  def cast_scalar(:integer, raw) when is_binary(raw) do
    case Integer.parse(String.trim(raw)) do
      {n, ""} -> {:ok, n}
      _partial -> :error
    end
  end

  def cast_scalar(:decimal, %Decimal{} = d), do: {:ok, d}
  def cast_scalar(:decimal, raw) when is_integer(raw), do: {:ok, Decimal.new(raw)}
  def cast_scalar(:decimal, raw) when is_float(raw), do: {:ok, Decimal.from_float(raw)}

  # `{decimal, ""}`, not `{decimal, _rest}`: a bound of "1.5abc" is a typo,
  # and reading 1.5 out of it applies a filter the reader did not ask for.
  def cast_scalar(:decimal, raw) when is_binary(raw) do
    case Decimal.parse(String.trim(raw)) do
      {d, ""} -> {:ok, d}
      _partial -> :error
    end
  end

  def cast_scalar(:boolean, raw) when is_boolean(raw), do: {:ok, raw}
  def cast_scalar(:boolean, "true"), do: {:ok, true}
  def cast_scalar(:boolean, "false"), do: {:ok, false}
  def cast_scalar(:timestamp, raw), do: cast_timestamp(raw)
  def cast_scalar(_type, _raw), do: :error

  defp cast_timestamp(nil), do: {:ok, nil}
  defp cast_timestamp(%DateTime{} = dt), do: {:ok, dt}

  defp cast_timestamp(raw) when is_binary(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _offset} ->
        {:ok, dt}

      {:error, _} ->
        # A `datetime-local` input posts "2026-08-27T09:30" — no zone, no
        # seconds. Read it as UTC rather than refusing the picker's own output.
        case NaiveDateTime.from_iso8601(pad_seconds(raw)) do
          {:ok, naive} -> {:ok, DateTime.from_naive!(naive, "Etc/UTC")}
          {:error, _} -> :error
        end
    end
  end

  defp cast_timestamp(_other), do: :error

  defp pad_seconds(raw) do
    if Regex.match?(~r/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}$/, raw), do: raw <> ":00", else: raw
  end

  ## Composition

  @doc """
  Moves every clause on a field outside `allowed` into `invalid` with reason
  `:not_allowed`. A page calls this with its own dimension list so a link
  carrying a dimension the page cannot apply renders as an ignored chip.
  """
  @spec validate(filter :: t(), allowed :: [atom()]) :: t()
  def validate(%__MODULE__{} = filter, allowed) when is_list(allowed) do
    {kept, dropped} = partition(filter.where, fn {field, _op, _value} -> field in allowed end)

    invalid =
      Enum.map(dropped, fn {field, op, value} ->
        %{param: Atom.to_string(field), raw: %{op: op, value: value}, reason: :not_allowed}
      end)

    %{filter | where: kept, invalid: filter.invalid ++ invalid}
  end

  @doc "Conjoins one leaf onto the filter."
  @spec put(filter :: t(), leaf :: leaf()) :: t()
  def put(%__MODULE__{} = filter, {field, op, _value} = leaf)
      when is_atom(field) and op in @ops do
    %{filter | where: conjoin(:and, Enum.reject([filter.where, leaf], &is_nil/1))}
  end

  @doc """
  Conjoins two filters. The right-hand time range wins when both carry one;
  invalid entries are concatenated.
  """
  @spec merge(left :: t(), right :: t()) :: t()
  def merge(%__MODULE__{} = left, %__MODULE__{} = right) do
    %__MODULE__{
      entity: left.entity || right.entity,
      time_range: right.time_range || left.time_range,
      where: conjoin(:and, Enum.reject([left.where, right.where], &is_nil/1)),
      invalid: left.invalid ++ right.invalid
    }
  end

  @doc """
  Removes clauses: every clause on a field when given its name, one exact
  leaf when given the leaf. Nodes left empty collapse.
  """
  @spec drop(filter :: t(), field_or_leaf :: atom() | leaf()) :: t()
  def drop(%__MODULE__{} = filter, field) when is_atom(field) do
    {kept, _dropped} = partition(filter.where, fn {f, _op, _value} -> f != field end)
    %{filter | where: kept}
  end

  def drop(%__MODULE__{} = filter, {_f, _op, _value} = leaf) do
    {kept, _dropped} = partition(filter.where, &(&1 != leaf))
    %{filter | where: kept}
  end

  @doc """
  Removes one value from a field's clauses: an `in`/`nin` loses that member
  (and goes when it was the last), an `eq`/`neq` on the value goes, a
  `between` goes when either bound is the value. What the ✕ on one chip does.
  """
  @spec without_value(filter :: t(), field :: atom(), value :: term()) :: t()
  def without_value(%__MODULE__{} = filter, field, value) when is_atom(field) do
    %{filter | where: prune(filter.where, field, value)}
  end

  defp prune(nil, _field, _value), do: nil

  defp prune({kind, children}, field, value) when kind in [:and, :or] do
    children
    |> Enum.map(&prune(&1, field, value))
    |> Enum.reject(&is_nil/1)
    |> then(&conjoin(kind, &1))
  end

  defp prune({:not, node}, field, value) do
    case prune(node, field, value) do
      nil -> nil
      pruned -> {:not, pruned}
    end
  end

  defp prune({field, op, members}, field, value) when op in [:in, :nin] do
    case Enum.reject(members, &same?(&1, value)) do
      [] -> nil
      rest -> {field, op, rest}
    end
  end

  defp prune({field, op, {min, max}}, field, value) when op == :between do
    if same?(min, value) or same?(max, value), do: nil, else: {field, op, {min, max}}
  end

  defp prune({field, op, current}, field, value) do
    if same?(current, value), do: nil, else: {field, op, current}
  end

  defp prune(leaf, _field, _value), do: leaf

  defp same?(a, b), do: a == b or to_string_safe(a) == to_string_safe(b)

  defp to_string_safe(%Decimal{} = d), do: Decimal.to_string(d, :normal)
  defp to_string_safe(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp to_string_safe(v) when is_binary(v) or is_atom(v) or is_number(v), do: to_string(v)
  defp to_string_safe(v), do: inspect(v)

  @doc """
  The top-level conjunctive clauses — the leaves a URL and a chip row can
  carry. A leaf under an `or`, or under a `not` that could not fold into its
  negation, is not one of them; `leaves/1` reaches those.
  """
  @spec clauses(filter :: t()) :: [leaf()]
  def clauses(%__MODULE__{where: nil}), do: []
  def clauses(%__MODULE__{where: {:and, children}}), do: Enum.filter(children, &leaf?/1)
  def clauses(%__MODULE__{where: leaf}) when tuple_size(leaf) == 3, do: [leaf]
  def clauses(%__MODULE__{}), do: []

  @doc """
  The top-level conjuncts `clauses/1` leaves out: an `or`, or a `not` over a
  branch — what a URL and a chip row of leaves cannot carry. A page whose
  controls post only `clauses/1` carries these through its edits with
  `carry/2`, so a condition that arrived as a spec is never dropped by one.
  """
  @spec compound(filter :: t()) :: [tree()]
  def compound(%__MODULE__{where: nil}), do: []
  def compound(%__MODULE__{where: {:and, children}}), do: Enum.reject(children, &leaf?/1)
  def compound(%__MODULE__{where: leaf}) when tuple_size(leaf) == 3, do: []
  def compound(%__MODULE__{where: node}), do: [node]

  @doc "Conjoins whole nodes — leaves or branches — onto the filter."
  @spec carry(filter :: t(), nodes :: [tree()]) :: t()
  def carry(%__MODULE__{} = filter, nodes) when is_list(nodes),
    do: %{filter | where: conjoin(:and, Enum.reject([filter.where | nodes], &is_nil/1))}

  @doc """
  Removes one top-level conjunct, exactly, and nothing beneath it — unlike
  `drop/2`, which removes a leaf wherever it occurs in the tree.
  """
  @spec drop_conjunct(filter :: t(), node :: tree()) :: t()
  def drop_conjunct(%__MODULE__{where: {:and, children}} = filter, node),
    do: %{filter | where: conjoin(:and, List.delete(children, node))}

  def drop_conjunct(%__MODULE__{where: node} = filter, node), do: %{filter | where: nil}
  def drop_conjunct(%__MODULE__{} = filter, _node), do: filter

  @doc "Every leaf in the tree, at any depth."
  @spec leaves(filter :: t()) :: [leaf()]
  def leaves(%__MODULE__{where: where}), do: collect(where)

  defp collect(nil), do: []
  defp collect({kind, children}) when kind in [:and, :or], do: Enum.flat_map(children, &collect/1)
  defp collect({:not, node}), do: collect(node)
  defp collect(leaf), do: [leaf]

  @doc "The set of fields the tree mentions."
  @spec fields(filter :: t()) :: [atom()]
  def fields(%__MODULE__{} = filter),
    do: filter |> leaves() |> Enum.map(fn {f, _op, _v} -> f end) |> Enum.uniq()

  # Splits a tree by a leaf predicate into the tree of kept leaves and the
  # list of dropped ones. Empty nodes collapse; a single-child `and`/`or`
  # becomes its child.
  defp partition(nil, _keep?), do: {nil, []}

  defp partition({kind, children}, keep?) when kind in [:and, :or] do
    {kept, dropped} = children |> Enum.map(&partition(&1, keep?)) |> Enum.unzip()
    {conjoin(kind, Enum.reject(kept, &is_nil/1)), List.flatten(dropped)}
  end

  defp partition({:not, node}, keep?) do
    case partition(node, keep?) do
      {nil, dropped} -> {nil, dropped}
      {kept, dropped} -> {{:not, kept}, dropped}
    end
  end

  defp partition(leaf, keep?) do
    if keep?.(leaf), do: {leaf, []}, else: {nil, [leaf]}
  end

  defp conjoin(_kind, []), do: nil
  defp conjoin(_kind, [node]), do: node
  defp conjoin(kind, nodes), do: {kind, flatten_same(kind, nodes)}

  # `and` of an `and` is one `and`: keeps the conjunctive subset flat.
  defp flatten_same(kind, nodes) do
    Enum.flat_map(nodes, fn
      {^kind, children} -> children
      node -> [node]
    end)
  end

  @doc "Negates a node, folding into the leaf's opposite operator where one exists."
  @spec negate(node :: tree()) :: tree()
  def negate({field, :exists, value}), do: {field, :exists, not value}

  def negate({field, op, value}) when is_map_key(@negated, op),
    do: {field, @negated[op], value}

  def negate({:not, node}), do: node
  def negate(node), do: {:not, node}

  defp leaf?({_f, op, _v}) when op in @ops, do: true
  defp leaf?(_node), do: false

  ## Time

  @doc """
  The absolute `{from, to}` a filter's range means at `now`. Either side is
  `nil` when unbounded; a missing range and `:all` are `{nil, nil}`.
  """
  @spec time_bounds(filter :: t(), now :: DateTime.t()) ::
          {DateTime.t() | nil, DateTime.t() | nil}
  def time_bounds(filter, now \\ DateTime.utc_now())
  def time_bounds(%__MODULE__{time_range: nil}, _now), do: {nil, nil}

  def time_bounds(%__MODULE__{time_range: %{window: window}}, now) when not is_nil(window),
    do: window_bounds(window, now)

  def time_bounds(%__MODULE__{time_range: %{from: from, to: to}}, _now), do: {from, to}

  @doc """
  When a relative window opens and closes, at `now`. A rolling window
  subtracts from `now` and never closes; a calendar window opens on a UTC
  boundary, and the three that name a period already over close on the next
  one (ADR-0080).
  """
  @spec window_bounds(window :: window(), now :: DateTime.t()) ::
          {DateTime.t() | nil, DateTime.t() | nil}
  def window_bounds(:hour, now), do: {DateTime.add(now, -1, :hour), nil}
  def window_bounds(:day, now), do: {DateTime.add(now, -1, :day), nil}
  def window_bounds(:week, now), do: {DateTime.add(now, -7, :day), nil}
  def window_bounds(:month, now), do: {DateTime.add(now, -30, :day), nil}
  def window_bounds(:quarter, now), do: {DateTime.add(now, -90, :day), nil}
  def window_bounds(:year, now), do: {DateTime.add(now, -365, :day), nil}
  def window_bounds(:all, _now), do: {nil, nil}
  def window_bounds(:today, now), do: {midnight(now), nil}

  def window_bounds(:yesterday, now) do
    today = midnight(now)
    {DateTime.add(today, -1, :day), today}
  end

  def window_bounds(:this_week, now), do: {monday(now), nil}

  def window_bounds(:last_week, now) do
    monday = monday(now)
    {DateTime.add(monday, -7, :day), monday}
  end

  def window_bounds(:this_month, now), do: {first_of_month(now), nil}

  def window_bounds(:last_month, now) do
    first = Date.beginning_of_month(DateTime.to_date(now))
    previous = Date.beginning_of_month(Date.add(first, -1))
    {at_midnight(previous), at_midnight(first)}
  end

  defp midnight(now), do: now |> DateTime.to_date() |> at_midnight()

  defp monday(now),
    do: now |> DateTime.to_date() |> Date.beginning_of_week() |> at_midnight()

  defp first_of_month(now),
    do: now |> DateTime.to_date() |> Date.beginning_of_month() |> at_midnight()

  defp at_midnight(date), do: DateTime.new!(date, ~T[00:00:00], "Etc/UTC")

  ## Serialisation

  @doc "The filter as the plain map `parse/2` reads. Round-trips."
  @spec to_map(filter :: t()) :: map()
  def to_map(%__MODULE__{} = filter) do
    %{}
    |> put_unless_nil("time_range", range_to_map(filter.time_range))
    |> put_unless_nil("where", node_to_map(filter.where))
  end

  defp put_unless_nil(map, _key, nil), do: map
  defp put_unless_nil(map, key, value), do: Map.put(map, key, value)

  defp range_to_map(nil), do: nil

  defp range_to_map(%{window: window}) when not is_nil(window),
    do: %{"window" => Atom.to_string(window)}

  defp range_to_map(%{from: from, to: to}) do
    %{}
    |> put_unless_nil("from", from && DateTime.to_iso8601(from))
    |> put_unless_nil("to", to && DateTime.to_iso8601(to))
  end

  defp node_to_map(nil), do: nil

  defp node_to_map({kind, children}) when kind in [:and, :or],
    do: %{Atom.to_string(kind) => Enum.map(children, &node_to_map/1)}

  defp node_to_map({:not, node}), do: %{"not" => node_to_map(node)}

  defp node_to_map({field, op, value}),
    do: %{Atom.to_string(field) => %{Atom.to_string(op) => value_to_map(value)}}

  defp value_to_map({min, max}), do: %{"min" => value_to_map(min), "max" => value_to_map(max)}
  defp value_to_map(list) when is_list(list), do: Enum.map(list, &value_to_map/1)
  defp value_to_map(%Decimal{} = d), do: Decimal.to_string(d, :normal)
  defp value_to_map(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp value_to_map(value), do: value

  ## In-memory evaluation

  @doc """
  Whether one in-memory row satisfies the filter — the mirror of
  `Ixway.Query.Filter.Ecto.apply/3` for rows that arrive by broadcast rather
  than by query. Rows are maps keyed by each field's `row` key in
  `Ixway.Query.Model` (`:resolved_model` for `model`, `:key_name` for `key`,
  and so on). Null and missing values follow the moduledoc.
  """
  @spec matches?(filter :: t(), row :: map()) :: boolean()
  def matches?(%__MODULE__{} = filter, row) when is_map(row) do
    in_range?(filter, row) and evaluate(filter.where, filter.entity, row) == true
  end

  defp in_range?(%__MODULE__{time_range: nil}, _row), do: true

  defp in_range?(%__MODULE__{} = filter, row) do
    case time_bounds(filter) do
      {nil, nil} ->
        true

      {from, to} ->
        field = Model.field(filter.entity, Model.time_field(filter.entity))

        case Map.fetch(row, field.row) do
          {:ok, %DateTime{} = at} ->
            (is_nil(from) or DateTime.compare(at, from) != :lt) and
              (is_nil(to) or DateTime.compare(at, to) == :lt)

          _missing ->
            false
        end
    end
  end

  @unknown_context "__ixway_unknown_context__"
  @doc "The dashboard selector's reserved value for missing work context."
  @spec unknown_context_value() :: String.t()
  def unknown_context_value, do: @unknown_context

  @doc "Include the missing-context bucket in any-of selections, including rows without a label."
  @spec expand_context_members(leaf()) :: tree()
  def expand_context_members({field, op, values} = leaf)
      when field in [:work_project, :work_repository, :work_workspace] and op in [:in, :nin] do
    if @unknown_context in values do
      known = Enum.reject(values, &(&1 == @unknown_context))
      missing = {field, :exists, op == :nin}

      case known do
        [] -> missing
        _ -> {if(op == :in, do: :or, else: :and), [missing, {field, op, known}]}
      end
    else
      leaf
    end
  end

  def expand_context_members(leaf), do: leaf

  # Three-valued, as SQL is: a leaf over a present-but-nil value is
  # `:unknown`, `not unknown` stays unknown, and only a `true` at the top
  # admits the row. Without this, `NOT (cost >= 1)` would admit an unpriced
  # row in memory that Postgres excludes.
  defp evaluate(nil, _entity, _row), do: true

  defp evaluate({:and, children}, entity, row) do
    children
    |> Enum.map(&evaluate(&1, entity, row))
    |> Enum.reduce(true, fn
      false, _acc -> false
      _value, false -> false
      :unknown, _acc -> :unknown
      _value, :unknown -> :unknown
      true, acc -> acc
    end)
  end

  defp evaluate({:or, children}, entity, row) do
    children
    |> Enum.map(&evaluate(&1, entity, row))
    |> Enum.reduce(false, fn
      true, _acc -> true
      _value, true -> true
      :unknown, _acc -> :unknown
      _value, :unknown -> :unknown
      false, acc -> acc
    end)
  end

  defp evaluate({:not, node}, entity, row) do
    case evaluate(node, entity, row) do
      :unknown -> :unknown
      value -> not value
    end
  end

  defp evaluate({name, op, value} = leaf, entity, row) do
    case expand_context_members(leaf) do
      ^leaf -> evaluate_leaf(name, op, value, entity, row)
      tree -> evaluate(tree, entity, row)
    end
  end

  defp evaluate_leaf(name, op, value, entity, row) do
    field = Model.field(entity, name)

    case Map.fetch(row, field.row) do
      :error -> op in [:neq, :nin]
      {:ok, nil} when op == :exists -> value == false
      {:ok, nil} -> :unknown
      {:ok, actual} -> compare(op, field.type, actual, value)
    end
  end

  defp compare(:exists, _type, _actual, wanted), do: wanted
  defp compare(:eq, type, actual, wanted), do: cmp(type, actual, wanted) == :eq
  defp compare(:neq, type, actual, wanted), do: cmp(type, actual, wanted) != :eq
  defp compare(:in, type, actual, wanted), do: Enum.any?(wanted, &(cmp(type, actual, &1) == :eq))
  defp compare(:nin, type, actual, wanted), do: not compare(:in, type, actual, wanted)
  defp compare(:gt, type, actual, wanted), do: cmp(type, actual, wanted) == :gt
  defp compare(:gte, type, actual, wanted), do: cmp(type, actual, wanted) != :lt
  defp compare(:lt, type, actual, wanted), do: cmp(type, actual, wanted) == :lt
  defp compare(:lte, type, actual, wanted), do: cmp(type, actual, wanted) != :gt

  defp compare(:between, type, actual, {min, max}),
    do:
      (is_nil(min) or compare(:gte, type, actual, min)) and
        (is_nil(max) or compare(:lte, type, actual, max))

  defp compare(:contains, _type, actual, wanted),
    do: String.contains?(String.downcase(to_string(actual)), String.downcase(wanted))

  defp compare(:starts_with, _type, actual, wanted),
    do: String.starts_with?(String.downcase(to_string(actual)), String.downcase(wanted))

  # A broadcast carries a Decimal column as a string; the ledger as a
  # Decimal. Comparing through Decimal means the two sides of the fold
  # cannot disagree by type.
  defp cmp(:decimal, actual, wanted) do
    with {:ok, a} <- cast_scalar(:decimal, actual),
         {:ok, w} <- cast_scalar(:decimal, wanted) do
      Decimal.compare(a, w)
    else
      :error -> :ne
    end
  end

  defp cmp(:timestamp, %DateTime{} = actual, %DateTime{} = wanted),
    do: DateTime.compare(actual, wanted)

  defp cmp(:timestamp, _actual, _wanted), do: :ne

  defp cmp(:integer, actual, wanted) when is_integer(actual) and is_integer(wanted),
    do: order(actual, wanted)

  defp cmp(:integer, _actual, _wanted), do: :ne
  defp cmp(:boolean, actual, wanted), do: if(actual == wanted, do: :eq, else: :ne)
  defp cmp(_string, actual, wanted), do: order(to_string(actual), to_string(wanted))

  defp order(a, b) when a < b, do: :lt
  defp order(a, b) when a > b, do: :gt
  defp order(_a, _b), do: :eq

  # The handful of structural keys `parse/2` reads, under either key kind.
  @keys %{
    "time_range" => :time_range,
    "where" => :where,
    "window" => :window,
    "from" => :from,
    "to" => :to,
    "min" => :min,
    "max" => :max
  }

  defp get(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Map.fetch!(@keys, key))
    end
  end
end
