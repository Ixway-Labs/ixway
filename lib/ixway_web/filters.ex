defmodule IxwayWeb.Filters do
  @moduledoc """
  The URL codec for `Ixway.Query.Filter`, and the page-integration contract
  every filter-bearing dashboard follows.

  A dashboard's filter state *is* its URL. This module reads a `%Filter{}`
  out of query params and writes one back, so that a link a reader edits by
  hand, a chip the bar renders, and a drill from another page
  (`IxwayWeb.Drill`) all speak one wire format.

  ## Wire format — the conjunctive subset

  One param per dimension, in the model's field name unless `url_name/1`
  spells it differently (`class` for `request_class`, `cost` for
  `cost_usd`, `session_id` for `asserted_session_id`). A name is read as
  the field the page lists under it: `outcome` is how a request ended on
  `/requests` and, spelling `routing_outcome`, how a routing attempt ended
  on `/routing`.

      ?status=ok                      eq
      ?backend[]=alpha&backend[]=beta in   (repeated with `[]`, as Plug decodes)
      ?not[class]=ixway_extraction    neq  (`not[class][]=…` repeated is nin)
      ?cost_min=1&cost_max=5          gte / lte / between, inclusive
      ?cost=unpriced | ?cost=priced   unpriced eq true | false
      ?purpose=login                  contains, on prose fields
      ?model=~opus                    contains, on string fields
      ?model=claude*                  starts_with
      ?user=*  |  ?not[user]=*        exists true | false
      ?window=week                    a relative preset, resolved at read time
      ?from=2026-08-27T00:00:00Z&to=… an absolute range, ISO-8601 UTC
      ?via=insights                   the origin nav id (see `via/1`)

  Older spellings keep resolving: `backend_id[]=` is `backend[]=`,
  `errors_only=true` is `not[status]=ok`, and the
  `cost`/`cost_min`/`cost_max` trio is what `/requests` has always used.
  A page that reads a param of its own beside the filter — `/composition`'s
  `tool=`, which focuses a panel rather than narrowing the breakdown — names
  it in `opts[:page_params]`, so the codec leaves it to the page instead of
  reporting it as a dimension nobody declared.
  A blank value (`status=`) is no constraint — and, for a dimension the
  page defaults, an explicit "no default" (see below). Sort, page and
  expansion state are not part of the filter: they are how one reader reads,
  not what the page shows. The request and session lists keep their sort and
  page in their own address (`IxwayWeb.ListState`, whose `sort`, `dir`,
  `page` and `per_page` are reserved here), so Back returns to the same rows.

  An `or`, or a `not` over anything but a leaf, cannot be spelled here; the
  query program owns those and they never appear in a dashboard URL.

  ## Never raises, never drops (R5)

  `parse/3` cannot fail. A param the model does not know
  (`reason: :unknown_dimension`), a known field the page did not list
  (`:not_on_this_page`), a value that will not cast (`:invalid_value`), an
  unknown `window` (`:unknown_window`) — each lands in `filter.invalid` and
  `<.scope_banner>` renders it as an *ignored* chip. A drill that lands on
  a page which cannot honour one of its dimensions therefore shows the whole
  population under a chip that says so, never a silent slice.

  The time range is a dimension like any other here: a page whose `dims`
  leave out `:window` — a session's request table, which is already bounded
  by the session — reports `window`, `from` and `to` as `:not_on_this_page`
  rather than applying a range it draws no control for.

  ## Defaults

  `opts[:defaults]` is a list of leaves a page applies when the URL says
  nothing about their field — `/sessions` hides the labeler's own traffic
  with `{:request_class, :nin, [...]}`. The default renders as an ordinary,
  removable chip; removing it encodes the blank marker `not[class]=`, which
  parses as "this dimension was mentioned, with no constraint", so the
  default stays off across later patches. `opts[:default_window]` works the
  same way for the time range and is omitted from the URL when in force.

  ## Page integration — the same lines everywhere

      @dims [:window, :key, :model, :backend, :request_class]
      @filter_opts [entity: :requests, default_window: :week]

      def handle_params(params, _uri, socket) do
        filter = IxwayWeb.Filters.parse(params, @dims, @filter_opts)
        via = IxwayWeb.Filters.via(params)
        {:noreply, socket |> assign(filter: filter, via: via) |> load()}
      end

      def handle_event("filter", params, socket),
        do: {:noreply, push_patch(socket, to: ~p"/spend?\#{IxwayWeb.Filters.to_params(params, @dims, @filter_opts)}")}

      def handle_event("clear", _params, socket),
        do: {:noreply, push_patch(socket, to: ~p"/spend")}

  `load/1` hands `socket.assigns.filter` to the query function, which
  composes it with `Ixway.Query.Filter.Ecto.apply/3`; a PubSub refresh
  re-runs `load/1` with the filter still in assigns, so a live page cannot
  lose its narrowing on a broadcast, and a broadcast row is admitted to the
  page only when `Ixway.Query.Filter.matches?/2` says so. The template
  renders `<.filter_bar>`, and `<.scope_banner>` under the heading, both
  from `IxwayWeb.FilterComponents`, with the same `@dims`/`@filter_opts`.
  """

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.Extract.WorkContext.Scope, as: WorkContextScope
  alias Ixway.Observe.Rollups
  alias Ixway.Org
  alias Ixway.Query.{Filter, Model}
  alias IxwayWeb.{AccessPolicy, Terms}
  alias Plug.Conn.Query

  @type dims :: [atom()]
  @type opts :: [
          entity: Model.entity(),
          default_window: Filter.window() | nil,
          defaults: [Filter.leaf()],
          page_params: [String.t()],
          via: atom() | nil
        ]

  @typedoc "An option a control offers: a bare value, or an id with the label a reader sees."
  @type option :: String.t() | {value :: String.t(), label :: String.t()}

  # Fields whose URL spelling differs from their model name.
  @names %{
    request_class: "class",
    cost_usd: "cost",
    asserted_session_id: "session_id",
    cache_miss_class: "cache_miss",
    policy_source: "policy",
    routing_outcome: "outcome",
    saving_usd: "saving"
  }

  # Older spellings, still read.
  @aliases %{"backend_id" => :backend}

  # Params that belong to the page or the transport, never to the filter.
  # `month` is the picker's month field: `to_params/3` turns it into
  # `from`/`to` and it never reaches a URL.
  @reserved ~w(via view tab turn page per_page sort dir month _target _csrf_token)

  @work_context_fields [:work_project, :work_repository, :work_workspace]

  @presets [:hour, :day, :week, :month, :quarter, :year, :all]

  # The one window set every Cost page offers (Spend, Prompt cache,
  # Workforce, Savings, Waste, Inference debt), so a figure read on one page
  # can be read over the same period on the next. Calendar months sit beside
  # the rolling ones because a month-end reader thinks in them. Nothing wider
  # than a quarter: the query surface refuses a window past its 90-day cap,
  # so a wider button here would be a figure nobody could open in Explore or
  # export. A wider range still arrives by URL and reads normally.
  @cost_presets [:day, :week, :month, :this_month, :last_month, :quarter]

  # The per-space sets ("How each measure is shown" in docs/design-system.md).
  # Each is a list a picker offers; every window `Ixway.Query.Filter` names
  # still parses on every page, and `presets_with/2` adds one a link brought.
  @gateway_presets [:hour, :day, :week]
  @org_presets [:day, :week, :month]
  @money_presets [:week, :month, :calendar_month]
  @list_presets [:hour, :day, :week, :month]

  @preset_labels %{
    hour: "1h",
    day: "24h",
    week: "7d",
    month: "30d",
    quarter: "90d",
    year: "1y",
    all: "All",
    today: "Today",
    yesterday: "Yesterday",
    this_week: "This week",
    last_week: "Last week",
    this_month: "This month",
    last_month: "Last month",
    calendar_month: "Month"
  }

  @window_phrases %{
    hour: "in the last hour",
    day: "in the last 24 hours",
    week: "in the last seven days",
    month: "in the last 30 days",
    quarter: "in the last 90 days",
    year: "in the last year",
    all: "over all time",
    today: "today",
    yesterday: "yesterday",
    this_week: "this week",
    last_week: "last week",
    this_month: "this month",
    last_month: "last month"
  }

  # The scope line's short form of a calendar window: lower case, because it
  # sits mid-line beside "mine" and "read".
  @calendar_short %{
    today: "today",
    yesterday: "yesterday",
    this_week: "this week",
    last_week: "last week",
    this_month: "this month",
    last_month: "last month"
  }

  @typedoc """
  What a window picker offers: a window `Ixway.Query.Filter` names, or
  `:calendar_month`, the month choice — not a window but a control that
  writes a whole UTC calendar month as `from`/`to` (see `to_params/3`).
  """
  @type preset :: Filter.window() | :calendar_month

  @doc "The relative presets a window picker offers, in order."
  @spec presets() :: [Filter.window()]
  def presets, do: @presets

  @doc """
  The window presets the Cost pages offered before the per-space sets. Kept
  so a caller that still names it renders as before; a page moving to its
  space's set takes `money_presets/0` (or `org_presets/0`) instead.
  """
  @spec cost_presets() :: [Filter.window()]
  def cost_presets, do: @cost_presets

  @doc """
  The Gateway space's presets: 1h, 24h, 7d. For the pages about how the
  gateway runs — Gateway overview, Traffic, Queue, Performance, Backends and
  the other Gateway entries.
  """
  @spec gateway_presets() :: [preset()]
  def gateway_presets, do: @gateway_presets

  @doc """
  The Organization and Personal spaces' presets: 24h, 7d, 30d. For the
  Organization overview, People and Workforce, the Agents tabs (Composition,
  Skills, MCP servers, Network, Applications, Bill of materials), Insights,
  Outputs and Repetition, and every Personal page (`/me`, `/me/outputs`,
  `/me/findings`) — except the lists under `list_presets/0`.
  """
  @spec org_presets() :: [preset()]
  def org_presets, do: @org_presets

  @doc """
  The Money pages' presets: 7d, 30d and the month choice (`:calendar_month`),
  which the picker draws as a month field that opens on the current month
  and writes the chosen month as `from`/`to`. For Spend, Prompt cache,
  Savings, Waste, Inference debt and the other Money entries.
  """
  @spec money_presets() :: [preset()]
  def money_presets, do: @money_presets

  @doc """
  The Requests, Sessions and Turns lists' presets: 1h, 24h, 7d, 30d. These
  lists open under more than one space, so they offer one set everywhere,
  Personal's own lists (`/me/requests`, `/me/sessions`) included.
  """
  @spec list_presets() :: [preset()]
  def list_presets, do: @list_presets

  @doc """
  The presets a picker offers for `filter`: `presets`, plus the filter's
  own window when a link brought one the set does not name — a saved view
  over 90 days, `window=all`, `window=hour` on an Organization page, or a
  calendar month — so the picker never hides the window the page is
  actually showing. An absolute range adds nothing: the custom range (or
  the month choice) shows it.
  """
  @spec presets_with(presets :: [preset()], filter :: Filter.t()) :: [preset()]
  def presets_with(presets, %Filter{time_range: %{window: window}}) when not is_nil(window) do
    if window in presets, do: presets, else: presets ++ [window]
  end

  def presets_with(presets, _filter), do: presets

  @doc "A preset's button label."
  @spec preset_label(window :: preset()) :: String.t()
  def preset_label(window), do: Map.fetch!(@preset_labels, window)

  @doc """
  The filter's window as the short form a page's scope line prints. The one
  short label: a page never keeps its own copy.

    * a rolling window is its preset label: `"1h"`, `"24h"`, `"7d"`, `"30d"`,
      `"90d"`, `"1y"`; `:all` is `"All"`;
    * a calendar window keeps its phrase, lower case: `"this month"`,
      `"last week"`;
    * an absolute range that is exactly one calendar month is that month,
      `"Nov 2026"`; any other is its bounds in `IxwayWeb.TimeText`'s
      `:short` form, `"Sep 26, 14:03 – Sep 27, 06:00 UTC"`,
      `"since Sep 26, 14:03 UTC"` or `"before Sep 27, 06:00 UTC"`;
    * no time range at all is `""`.

  `IxwayWeb.ScopeLine` renders the same text with the bounds localised.
  """
  @spec window_short(filter :: Filter.t()) :: String.t()
  def window_short(%Filter{time_range: nil}), do: ""

  def window_short(%Filter{time_range: %{window: window}})
      when is_map_key(@calendar_short, window),
      do: @calendar_short[window]

  def window_short(%Filter{time_range: %{window: window}}) when not is_nil(window),
    do: preset_label(window)

  def window_short(%Filter{time_range: range}) do
    case month_of(range) do
      {first, _last} -> IxwayWeb.TimeText.format(first, :month)
      nil -> range_short(range)
    end
  end

  defp range_short(%{from: nil, to: to}), do: "before #{IxwayWeb.TimeText.format(to, :short)}"
  defp range_short(%{from: from, to: nil}), do: "since #{IxwayWeb.TimeText.format(from, :short)}"

  defp range_short(%{from: from, to: to}),
    do:
      "#{from |> IxwayWeb.TimeText.format(:short) |> String.trim_trailing(" UTC")} – " <>
        IxwayWeb.TimeText.format(to, :short)

  @doc "How a field is spelled in a URL."
  @spec url_name(field :: atom()) :: String.t()
  def url_name(field), do: Map.get(@names, field, Atom.to_string(field))

  ## Parsing

  @doc """
  Reads a page's filter out of its params. `dims` is the page's allowlist
  of model fields (plus `:window` when it reads a time range); see the
  moduledoc for `opts`. Never raises on params; raises on a `dims` entry
  the entity does not declare, which is a page bug.
  """
  @spec parse(params :: map(), dims :: dims(), opts :: opts()) :: Filter.t()
  def parse(params, dims, opts) when is_map(params) do
    entity = Keyword.fetch!(opts, :entity)
    fields = page_fields(entity, dims)
    lookup = lookup(entity, fields)

    {range, time_invalid} = if :window in dims, do: parse_time(params), else: unwindowed(params)
    page_params = Keyword.get(opts, :page_params, [])

    params =
      if params["cost"] == "unpriced",
        do: Map.drop(params, ["cost_min", "cost_max"]),
        else: params

    {clauses, bounds, mentioned, invalid} =
      params
      |> Enum.reject(fn {key, _value} -> to_string(key) in page_params end)
      |> Enum.reduce({[], %{}, MapSet.new(), []}, fn {key, value}, acc ->
        parse_param(to_string(key), value, fields, lookup, acc)
      end)

    clauses = Enum.reverse(clauses, bound_clauses(bounds))

    defaults =
      opts
      |> Keyword.get(:defaults, [])
      |> Enum.reject(fn {field, _op, _value} -> MapSet.member?(mentioned, field) end)

    range =
      if is_nil(range) and :window in dims and Keyword.get(opts, :default_window) do
        %{window: Keyword.fetch!(opts, :default_window), from: nil, to: nil}
      else
        range
      end

    filter = %{
      Filter.new(entity)
      | time_range: range,
        invalid: time_invalid ++ Enum.reverse(invalid)
    }

    Enum.reduce(clauses ++ defaults, filter, &Filter.put(&2, &1))
  end

  # The page's fields, by their declared model entries. A dim the entity
  # does not know is a page bug and says so at development time, and so is
  # a page listing two fields one URL name spells (see `lookup/2`).
  defp page_fields(entity, dims) do
    fields =
      for dim <- dims, dim != :window, into: %{} do
        case Model.field(entity, dim) do
          nil ->
            raise ArgumentError, "#{inspect(entity)} declares no field #{inspect(dim)} for dims"

          field ->
            {dim, field}
        end
      end

    case fields
         |> Map.keys()
         |> Enum.group_by(&url_name/1)
         |> Enum.find(&match?({_, [_, _ | _]}, &1)) do
      nil ->
        fields

      {name, clashing} ->
        raise ArgumentError,
              "dims #{inspect(Enum.sort(clashing))} are all spelled #{inspect(name)} in a URL"
    end
  end

  # URL name → field, for every field the entity has — its own and the
  # dotted ones its `:one` joins reach — so a param naming a real field the
  # page did not list is told apart from one naming nothing. A dotted name
  # carries a `.` and an own name never does, so the two cannot collide.
  #
  # Two own fields can share a spelling: `outcome` is how a request ended on
  # `/requests` and, as `routing_outcome`'s short name, how a routing attempt
  # ended on `/routing`. The page's own fields therefore win their names, so
  # each page reads `outcome` as the field it offers; `page_fields/2` refuses
  # a page that lists both.
  defp lookup(entity, page_fields) do
    named =
      Map.new(Model.fields(entity) ++ Model.joined_fields(entity), &{url_name(&1.name), &1})

    named =
      Enum.reduce(page_fields, named, fn {_dim, f}, acc -> Map.put(acc, url_name(f.name), f) end)

    Enum.reduce(@aliases, named, fn {alias_name, field_name}, acc ->
      case Model.field(entity, field_name) do
        nil -> acc
        field -> Map.put_new(acc, alias_name, field)
      end
    end)
  end

  defp parse_time(params) do
    window = blank(params["window"])
    from = blank(params["from"])
    to = blank(params["to"])

    cond do
      window ->
        case Filter.cast_window(window) do
          {:ok, preset} -> {%{window: preset, from: nil, to: nil}, []}
          :error -> {nil, [%{param: "window", raw: window, reason: :unknown_window}]}
        end

      from || to ->
        with {:ok, from} <- cast_stamp(from),
             {:ok, to} <- cast_stamp(to) do
          {%{window: nil, from: from, to: to}, []}
        else
          :error ->
            {nil, [%{param: "from/to", raw: %{from: from, to: to}, reason: :invalid_value}]}
        end

      true ->
        {nil, []}
    end
  end

  defp cast_stamp(nil), do: {:ok, nil}
  defp cast_stamp(raw), do: Filter.cast_scalar(:timestamp, raw)

  # A page with no window control applies no range. One ignored chip per
  # param the link carried, each with its own raw value, so the banner says
  # `window=week` rather than a map of three.
  defp unwindowed(params) do
    invalid =
      Enum.flat_map(~w(window from to), fn name ->
        case blank(params[name]) do
          nil -> []
          raw -> [%{param: name, raw: raw, reason: :not_on_this_page}]
        end
      end)

    {nil, invalid}
  end

  defp parse_param(key, _value, _fields, _lookup, acc) when key in @reserved, do: acc
  defp parse_param(key, _value, _fields, _lookup, acc) when key in ~w(window from to), do: acc

  defp parse_param("not", %{} = negated, fields, lookup, acc) do
    Enum.reduce(negated, acc, fn {sub, value}, acc ->
      parse_dimension(to_string(sub), value, true, fields, lookup, acc)
    end)
  end

  defp parse_param("not", value, _fields, _lookup, {clauses, bounds, mentioned, invalid}),
    do:
      {clauses, bounds, mentioned,
       [%{param: "not", raw: value, reason: :invalid_value} | invalid]}

  # The ledger's oldest spelling of "status != ok"; reads as the negated
  # status clause so the chip and the URL it writes back are the same thing.
  defp parse_param("errors_only", value, fields, _lookup, {clauses, bounds, mentioned, invalid}) do
    cond do
      not Map.has_key?(fields, :status) ->
        {clauses, bounds, mentioned,
         [%{param: "errors_only", raw: value, reason: :not_on_this_page} | invalid]}

      value in ["true", "1", true] ->
        {[{:status, :neq, "ok"} | clauses], bounds, MapSet.put(mentioned, :status), invalid}

      value in [nil, "", "false", "0", false] ->
        {clauses, bounds, mentioned, invalid}

      true ->
        {clauses, bounds, mentioned,
         [%{param: "errors_only", raw: value, reason: :invalid_value} | invalid]}
    end
  end

  defp parse_param("cost", value, fields, lookup, {clauses, bounds, mentioned, invalid} = acc) do
    cond do
      not Map.has_key?(fields, :unpriced) ->
        parse_dimension("cost", value, false, fields, lookup, acc)

      blank(value) == nil ->
        {clauses, bounds, MapSet.put(mentioned, :unpriced), invalid}

      value == "unpriced" ->
        {[{:unpriced, :eq, true} | clauses], bounds, MapSet.put(mentioned, :unpriced), invalid}

      value == "priced" ->
        {[{:unpriced, :eq, false} | clauses], bounds, MapSet.put(mentioned, :unpriced), invalid}

      true ->
        {clauses, bounds, mentioned,
         [%{param: "cost", raw: value, reason: :invalid_value} | invalid]}
    end
  end

  defp parse_param(key, value, fields, lookup, acc) do
    case bound(key) do
      {base, side} when is_map_key(lookup, base) ->
        parse_bound(base, side, value, fields, lookup, acc)

      _not_a_bound ->
        parse_dimension(key, value, false, fields, lookup, acc)
    end
  end

  defp bound(key) do
    cond do
      String.ends_with?(key, "_min") -> {String.trim_trailing(key, "_min"), :min}
      String.ends_with?(key, "_max") -> {String.trim_trailing(key, "_max"), :max}
      true -> nil
    end
  end

  defp parse_bound(base, side, value, fields, lookup, {clauses, bounds, mentioned, invalid} = acc) do
    field = Map.fetch!(lookup, base)
    param = "#{base}_#{side}"

    cond do
      not Map.has_key?(fields, field.name) ->
        parse_dimension(param, value, false, fields, lookup, acc)

      field.type not in [:integer, :decimal, :timestamp] ->
        {clauses, bounds, mentioned,
         [%{param: param, raw: value, reason: :op_not_allowed} | invalid]}

      blank(value) == nil ->
        {clauses, bounds, MapSet.put(mentioned, field.name), invalid}

      true ->
        case Filter.cast_scalar(field.type, value) do
          {:ok, cast} ->
            bounds = Map.update(bounds, field.name, %{side => cast}, &Map.put(&1, side, cast))
            {clauses, bounds, MapSet.put(mentioned, field.name), invalid}

          :error ->
            {clauses, bounds, mentioned,
             [%{param: param, raw: value, reason: :invalid_value} | invalid]}
        end
    end
  end

  defp parse_dimension(
         name,
         value,
         negated?,
         fields,
         lookup,
         {clauses, bounds, mentioned, invalid}
       ) do
    param = if negated?, do: "not[#{name}]", else: name

    case Map.fetch(lookup, name) do
      :error ->
        {clauses, bounds, mentioned,
         [%{param: param, raw: value, reason: :unknown_dimension} | invalid]}

      {:ok, %{name: field_name}} when not is_map_key(fields, field_name) ->
        {clauses, bounds, mentioned,
         [%{param: param, raw: value, reason: :not_on_this_page} | invalid]}

      {:ok, field} ->
        case leaf(field, value, negated?) do
          :none ->
            {clauses, bounds, MapSet.put(mentioned, field.name), invalid}

          {:ok, leaf} ->
            {[leaf | clauses], bounds, MapSet.put(mentioned, field.name), invalid}

          :error ->
            {clauses, bounds, mentioned,
             [%{param: param, raw: value, reason: :invalid_value} | invalid]}
        end
    end
  end

  # A list is any-of even when it holds one value: `backend[]=alpha` is a
  # chip, and a chip's clause is `in`, so toggling a second one extends it.
  defp leaf(field, values, negated?) when is_list(values) do
    unknown = Filter.unknown_context_value()

    case values |> Enum.reject(&(blank(&1) == nil)) |> Enum.uniq() do
      [] ->
        :none

      [^unknown] when field.name in @work_context_fields ->
        {:ok, {field.name, :exists, negated?}}

      [one] when field.type == :boolean or one == "*" ->
        leaf(field, one, negated?)

      both when field.type == :boolean and both in [["true", "false"], ["false", "true"]] ->
        {:ok, {field.name, :exists, not negated?}}

      some ->
        Filter.cast_value(field, :in, some) |> wrap(field.name, if(negated?, do: :nin, else: :in))
    end
  end

  defp leaf(_field, "", _negated?), do: :none
  defp leaf(field, "*", negated?), do: {:ok, {field.name, :exists, not negated?}}

  defp leaf(%{type: :prose} = field, value, negated?) when is_binary(value),
    do: {:ok, {field.name, :contains, value}} |> negate_if(negated?)

  defp leaf(%{type: :string} = field, "~" <> text, negated?),
    do: {:ok, {field.name, :contains, text}} |> negate_if(negated?)

  defp leaf(field, value, negated?) when is_binary(value) do
    cond do
      field.name in @work_context_fields and value == Filter.unknown_context_value() ->
        {:ok, {field.name, :exists, negated?}}

      field.type == :string and String.ends_with?(value, "*") ->
        {:ok, {field.name, :starts_with, String.trim_trailing(value, "*")}} |> negate_if(negated?)

      true ->
        Filter.cast_value(field, :eq, value)
        |> wrap(field.name, if(negated?, do: :neq, else: :eq))
    end
  end

  defp leaf(_field, _value, _negated?), do: :error

  defp wrap({:ok, value}, name, op), do: {:ok, {name, op, value}}
  defp wrap({:error, _reason}, _name, _op), do: :error

  defp negate_if({:ok, leaf}, true), do: {:ok, Filter.negate(leaf)}
  defp negate_if(result, _negated?), do: result

  defp bound_clauses(bounds) do
    Enum.map(bounds, fn
      {field, %{min: min, max: max}} -> {field, :between, {min, max}}
      {field, %{min: min}} -> {field, :gte, min}
      {field, %{max: max}} -> {field, :lte, max}
    end)
  end

  defp blank(nil), do: nil
  defp blank(""), do: nil
  defp blank(value) when is_binary(value), do: value
  defp blank(value), do: value

  @doc "Form values for context selectors, while URLs keep the normal exists-false encoding."
  @spec control_params(filter :: Filter.t(), opts :: opts()) :: map()
  def control_params(filter, opts) do
    Enum.reduce(@work_context_fields, encode(filter, opts), fn field, params ->
      if {field, :exists, false} in Filter.clauses(filter),
        do: unknown_control_params(params, url_name(field)),
        else: params
    end)
  end

  defp unknown_control_params(params, name) do
    negated = Map.delete(Map.get(params, "not", %{}), name)
    params = Map.put(params, name, Filter.unknown_context_value())

    if map_size(negated) == 0,
      do: Map.delete(params, "not"),
      else: Map.put(params, "not", negated)
  end

  ## Encoding

  @doc """
  The query params a filter encodes to, as a map `~p"/path?\#{...}"` and
  `link/3` accept. The default window, when in force, is omitted; a
  defaulted dimension with no clause writes its blank marker so the default
  stays off. Clauses outside the conjunctive subset are not encodable and
  are left out.
  """
  @spec encode(filter :: Filter.t(), opts :: opts()) :: map()
  def encode(%Filter{} = filter, opts \\ []) do
    default_window = Keyword.get(opts, :default_window)

    params =
      filter
      |> Filter.clauses()
      |> Enum.reduce(
        encode_time(filter.time_range, default_window),
        &encode_clause(&1, &2, filter.entity)
      )

    opts
    |> Keyword.get(:defaults, [])
    |> Enum.map(fn {field, _op, _value} -> field end)
    |> Enum.uniq()
    |> Enum.reject(&(&1 in Filter.fields(filter)))
    |> Enum.reduce(params, fn field, acc -> put_not(acc, url_name(field), "") end)
  end

  defp encode_time(nil, _default), do: %{}

  # The default preset in force is omitted. Guarded: an absolute range has
  # `window: nil`, and on a page with no default window it would otherwise
  # match this clause and vanish from the URL.
  defp encode_time(%{window: window}, window) when not is_nil(window), do: %{}

  defp encode_time(%{window: window}, _default) when not is_nil(window),
    do: %{"window" => Atom.to_string(window)}

  defp encode_time(%{from: from, to: to}, _default) do
    %{}
    |> put_present("from", from && DateTime.to_iso8601(from))
    |> put_present("to", to && DateTime.to_iso8601(to))
  end

  defp encode_clause({:unpriced, :eq, true}, acc, _entity), do: Map.put(acc, "cost", "unpriced")
  defp encode_clause({:unpriced, :eq, false}, acc, _entity), do: Map.put(acc, "cost", "priced")

  defp encode_clause({field, :eq, value}, acc, _entity),
    do: Map.put(acc, url_name(field), str(value))

  defp encode_clause({field, :in, values}, acc, _entity),
    do: Map.put(acc, url_name(field), Enum.map(values, &str/1))

  defp encode_clause({field, :neq, value}, acc, _entity),
    do: put_not(acc, url_name(field), str(value))

  defp encode_clause({field, :nin, values}, acc, _entity),
    do: put_not(acc, url_name(field), Enum.map(values, &str/1))

  defp encode_clause({field, :gte, value}, acc, _entity),
    do: Map.put(acc, url_name(field) <> "_min", str(value))

  defp encode_clause({field, :lte, value}, acc, _entity),
    do: Map.put(acc, url_name(field) <> "_max", str(value))

  defp encode_clause({field, :between, {min, max}}, acc, _entity) do
    acc
    |> put_present(url_name(field) <> "_min", str(min))
    |> put_present(url_name(field) <> "_max", str(max))
  end

  defp encode_clause({field, :contains, value}, acc, entity),
    do: Map.put(acc, url_name(field), contains_prefix(entity, field) <> value)

  defp encode_clause({field, :starts_with, value}, acc, _entity),
    do: Map.put(acc, url_name(field), value <> "*")

  defp encode_clause({field, :exists, true}, acc, _entity), do: Map.put(acc, url_name(field), "*")

  defp encode_clause({field, :exists, false}, acc, _entity),
    do: put_not(acc, url_name(field), "*")

  # Strict bounds have no URL spelling; the codec only ever writes what it
  # can read back.
  defp encode_clause({_field, _strict, _value}, acc, _entity), do: acc

  # A prose field reads a bare value as `contains`; a string field needs
  # the `~` to tell it from equality.
  defp contains_prefix(entity, field) do
    case Model.field(entity, field) do
      %{type: :prose} -> ""
      _other -> "~"
    end
  end

  defp put_not(acc, name, value),
    do: Map.update(acc, "not", %{name => value}, &Map.put(&1, name, value))

  defp put_present(acc, _key, nil), do: acc
  defp put_present(acc, key, value), do: Map.put(acc, key, value)

  defp str(%Decimal{} = d), do: Decimal.to_string(d, :normal)
  defp str(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp str(nil), do: nil
  defp str(value), do: to_string(value)

  @doc """
  Form params from the `"filter"` event, as the query params to patch to:
  parsed with `parse/3`, then encoded. The form posts every control at
  once, so `_target` decides between the ways of stating a time range — a
  preset click drops any absolute bounds, typing a bound drops the preset,
  and choosing a month (`month=2026-11`, the `:calendar_month` choice)
  becomes that whole UTC calendar month as `from`/`to`
  (`from=2026-11-01T00:00:00Z&to=2026-12-01T00:00:00Z`), which every page
  that reads a window already parses and `calendar_month?/1` recognises.
  The month field never reaches the URL.
  """
  @spec to_params(params :: map(), dims :: dims(), opts :: opts()) :: map()
  def to_params(params, dims, opts) do
    params =
      case params["_target"] do
        ["window" | _] -> Map.drop(params, ["from", "to"])
        [side | _] when side in ["from", "to"] -> Map.delete(params, "window")
        ["month" | _] -> month_params(params)
        _other -> params
      end
      |> Map.delete("month")

    params =
      if params["_target"] == ["cost"] and params["cost"] != "priced",
        do: Map.drop(params, ["cost_min", "cost_max"]),
        else: params

    params |> parse(dims, opts) |> encode(opts)
  end

  # A chosen month as the absolute range it names; a blank or unreadable
  # month leaves the time range as it was.
  defp month_params(%{"month" => month} = params) when is_binary(month) do
    case Date.from_iso8601(String.trim(month) <> "-01") do
      {:ok, first} ->
        next = first |> Date.end_of_month() |> Date.add(1)

        params
        |> Map.delete("window")
        |> Map.put("from", "#{Date.to_iso8601(first)}T00:00:00Z")
        |> Map.put("to", "#{Date.to_iso8601(next)}T00:00:00Z")

      {:error, _reason} ->
        params
    end
  end

  defp month_params(params), do: params

  @doc """
  The month the picker's month field shows for `filter`, as `"YYYY-MM"`
  resolved at `now`: an absolute range that is exactly one calendar month,
  `this_month` or `last_month`. `nil` for any other window, so the field
  stays empty and opens on the current month.
  """
  @spec picker_month(filter :: Filter.t(), now :: DateTime.t()) :: String.t() | nil
  def picker_month(filter, now \\ DateTime.utc_now())

  def picker_month(%Filter{time_range: %{window: :this_month}}, now),
    do: now |> DateTime.to_date() |> month_value()

  def picker_month(%Filter{time_range: %{window: window} = range}, now)
      when window in [nil, :last_month] do
    case calendar_month(range, now) do
      {first, _last} -> month_value(first)
      nil -> nil
    end
  end

  def picker_month(%Filter{}, _now), do: nil

  defp month_value(%Date{} = day), do: day |> Date.to_iso8601() |> binary_part(0, 7)

  @doc """
  A path with the filter encoded, for cross-page links: `link("/sessions",
  filter, via: :spend)`. Unknown `via` values are dropped rather than sent.
  A path that already carries a query string (`/composition?tool=Bash`,
  the page's own param) is extended, not replaced.
  """
  @spec link(path :: String.t(), filter :: Filter.t(), opts :: opts()) :: String.t()
  def link(path, %Filter{} = filter, opts \\ []) do
    query =
      filter
      |> encode(opts)
      |> put_present(
        "via",
        opts |> Keyword.get(:via) |> nav_entry() |> then(&(&1 && Atom.to_string(&1.id)))
      )

    cond do
      query == %{} -> path
      String.contains?(path, "?") -> path <> "&" <> Query.encode(query)
      true -> path <> "?" <> Query.encode(query)
    end
  end

  ## A saved view's params

  @doc """
  The params a saved view keeps for a page's URL (ADR-0217): `parse/3` with
  the page's spec, then `encode/2`, with three differences from the URL the
  page writes.

    * **The window is always explicit**, the page's default included, so a
      view's period does not move when a page's default does. A relative
      preset still re-resolves when the view opens; an absolute `from`/`to`
      stays fixed.
    * **A default in force is left out**, so the view follows the page's
      population policy. A default the reader removed keeps its blank marker
      (`not[class]=`), so it stays off.
    * **The page's own params** (`opts[:page_params]`) are kept when set.

  Nothing else survives: sort, paging, `via` and every param the codec
  ignored (`parse/3`'s `invalid`, which a save dialog lists as not saved).
  Pure, so "is the reader on this view?" is equality of two results.
  """
  @spec view_params(params :: map(), dims :: dims(), opts :: opts()) :: map()
  def view_params(params, dims, opts) when is_map(params) do
    filter = parse(params, dims, opts)
    defaults = Keyword.get(opts, :defaults, [])
    clauses = Filter.clauses(filter)
    {in_force, off} = Enum.split_with(defaults, &(&1 in clauses))

    kept =
      Enum.reduce(
        clauses -- in_force,
        %{Filter.new(filter.entity) | time_range: filter.time_range},
        &Filter.put(&2, &1)
      )

    encoded =
      encode(kept, opts |> Keyword.delete(:default_window) |> Keyword.put(:defaults, off))

    opts
    |> Keyword.get(:page_params, [])
    |> Enum.reduce(encoded, fn name, acc ->
      case params[name] do
        value when is_binary(value) and value != "" -> Map.put(acc, name, value)
        _absent -> acc
      end
    end)
  end

  ## Carrying a reader's context to a sibling page

  @doc """
  The part of `filter` another page reads, as that page's filter — what a
  tab carries (`IxwayWeb.Layouts.page_tabs/1`). `to` is the target page's
  `{dims, opts}`; `from` is the origin page's opts.

    * **The time range** crosses whole — a preset, a calendar window or an
      absolute `from`/`to` — when the target lists `:window`. `parse/3`
      reads every window `Ixway.Query.Filter` names on every page that
      lists one, and a picker whose presets leave it out adds it
      (`presets_with/2`).
    * **A clause** crosses when the target lists its field *and* it is the
      same field there: both pages read one entity, or the target's entity
      declares the field with the same type and option source. `kind` is a
      labeled product kind on Sessions and Turns and a produced artifact on
      Outputs, so it does not cross between them; `id` is each entity's own
      row, so it crosses only within one entity. A field the target does not
      list stays behind rather than landing there as an ignored chip.
    * **The origin's defaults** (`from[:defaults]`) stay behind: they are
      that page's policy, not the reader's narrowing, and a target with the
      same default applies its own.

  Nothing else is in a filter, so sort, paging, open panels, `via`, a page's
  own params (`tool=`, `profile=`) and a param the origin already ignored
  never cross.
  """
  @spec carry(filter :: Filter.t(), to :: {dims(), opts()}, from :: opts()) :: Filter.t()
  def carry(%Filter{} = filter, {dims, opts}, from \\ []) do
    entity = Keyword.fetch!(opts, :entity)
    defaults = Keyword.get(from, :defaults, [])
    range = if :window in dims, do: filter.time_range

    filter
    |> Filter.clauses()
    |> Enum.reject(&(&1 in defaults))
    |> Enum.filter(fn {field, _op, _value} ->
      field in dims and same_field?(filter.entity, entity, field)
    end)
    |> Enum.reduce(%{Filter.new(entity) | time_range: range}, &Filter.put(&2, &1))
  end

  defp same_field?(entity, entity, _field), do: true
  defp same_field?(_from, _to, :id), do: false

  defp same_field?(from, to, field) do
    case {Model.field(from, field), Model.field(to, field)} do
      {%{type: type, options: options}, %{type: type, options: options}} -> true
      _different -> false
    end
  end

  @doc """
  Whether a time range is exactly one UTC calendar month: `last_month`, or an
  absolute range from midnight on a month's first day to midnight on the
  next month's. `this_month` is not — it runs to now, not to the month's end
  — and no other window is a month. Pure: a relative window answers the same
  whenever it is asked.
  """
  @spec calendar_month?(time_range :: Filter.time_range() | nil) :: boolean()
  def calendar_month?(%{window: nil} = range), do: month_of(range) != nil
  def calendar_month?(%{window: window}), do: window == :last_month
  def calendar_month?(nil), do: false

  @doc """
  The calendar month a time range is exactly (see `calendar_month?/1`) as
  its first and last day, resolved at `now` — or `nil`.
  """
  @spec calendar_month(time_range :: Filter.time_range() | nil, now :: DateTime.t()) ::
          {first_day :: Date.t(), last_day :: Date.t()} | nil
  def calendar_month(nil, _now), do: nil

  def calendar_month(range, now) do
    {from, to} = Filter.time_bounds(%Filter{time_range: range}, now)
    month_of(%{from: from, to: to})
  end

  defp month_of(%{from: %DateTime{} = from, to: %DateTime{} = to}) do
    first = DateTime.to_date(from)
    last = Date.end_of_month(first)

    if first.day == 1 and midnight?(from) and midnight?(to) and
         DateTime.to_date(to) == Date.add(last, 1),
       do: {first, last}
  end

  defp month_of(_range), do: nil

  defp midnight?(%DateTime{time_zone: "Etc/UTC"} = dt),
    do: Time.compare(DateTime.to_time(dt), ~T[00:00:00]) == :eq

  defp midnight?(_dt), do: false

  @doc """
  Why a filtered page's table is empty: `:filtered` when a clause past the
  page's defaults is in force, so clearing could bring rows back; otherwise
  `:window`, the time range alone. See `IxwayWeb.DashboardComponents.empty_state/1`.
  """
  @spec empty_reason(filter :: Filter.t(), opts :: opts()) :: :filtered | :window
  def empty_reason(%Filter{} = filter, opts) do
    defaults = Keyword.get(opts, :defaults, [])
    if Enum.sort(Filter.clauses(filter)) != Enum.sort(defaults), do: :filtered, else: :window
  end

  @doc """
  An empty table's title under `empty_reason/2`: "No sessions match these
  filters", or "No sessions in the last seven days".
  """
  @spec empty_title(filter :: Filter.t(), opts :: opts(), noun :: String.t()) :: String.t()
  def empty_title(%Filter{} = filter, opts, noun) do
    case empty_reason(filter, opts) do
      :filtered -> "No #{noun} match these filters"
      :window -> String.trim("No #{noun} #{window_label(filter)}")
    end
  end

  @doc """
  Whether a clause past the page's defaults is in force — the scope line's
  `filtered` segment (`IxwayWeb.ScopeLine`). The window alone is not a
  filter: the scope line already names it.
  """
  @spec filtered?(filter :: Filter.t(), opts :: opts()) :: boolean()
  def filtered?(%Filter{} = filter, opts), do: empty_reason(filter, opts) == :filtered

  @doc """
  The filter's window resolved at `now` for a page that compares it with the
  period before: `from`, `to` (`now` for a window still open) and
  `prev_from`, the start of the equally long period that ends at `from` —
  the shape `Ixway.MyUsage.bounds/2` returns, for any window the shared
  picker can write. A window with no start (`all`, or a range with only a
  `to`) has no previous period: `from` is the Unix epoch and `prev_from`
  equals it.
  """
  @spec period_bounds(filter :: Filter.t(), now :: DateTime.t()) :: %{
          from: DateTime.t(),
          to: DateTime.t(),
          prev_from: DateTime.t()
        }
  def period_bounds(%Filter{} = filter, now \\ DateTime.utc_now()) do
    case Filter.time_bounds(filter, now) do
      {nil, to} ->
        %{from: ~U[1970-01-01 00:00:00Z], to: to || now, prev_from: ~U[1970-01-01 00:00:00Z]}

      {from, to} ->
        to = to || now
        %{from: from, to: to, prev_from: DateTime.add(from, -DateTime.diff(to, from))}
    end
  end

  @doc "Whether the filter narrows past the page's defaults — what enables Clear."
  @spec narrowed?(filter :: Filter.t(), opts :: opts()) :: boolean()
  def narrowed?(%Filter{} = filter, opts) do
    default_window = Keyword.get(opts, :default_window)
    defaults = Keyword.get(opts, :defaults, [])

    range_narrows? =
      case filter.time_range do
        nil -> false
        %{window: ^default_window} when not is_nil(default_window) -> false
        _range -> true
      end

    range_narrows? or Enum.sort(Filter.clauses(filter)) != Enum.sort(defaults)
  end

  ## Origin

  @doc """
  The origin a link arrived from, as a nav id from
  `IxwayWeb.Layouts.nav_pages/0` — a closed enum, never a free URL.
  Anything else is `nil`.
  """
  @spec via(params :: map()) :: atom() | nil
  def via(%{"via" => "my_applications"}), do: :applications
  def via(%{"via" => "cfg_routing"}), do: :cfg_routing
  def via(%{"via" => "route_inspector"}), do: :routing

  def via(params) do
    case params["via"] do
      id when is_binary(id) ->
        nav_entries() |> Enum.find(&(Atom.to_string(&1.id) == id)) |> then(&(&1 && &1.id))

      _other ->
        nil
    end
  end

  @doc "The nav entry (`id`, `label`, `path`, `icon`) for a nav id, or `nil`."
  @spec nav_entry(id :: atom() | nil) :: map() | nil
  def nav_entry(:cfg_routing),
    do: %{id: :cfg_routing, path: "/configure/routing", icon: "hero-map", label: "Routing"}

  def nav_entry(nil), do: nil
  def nav_entry(id), do: Enum.find(nav_entries(), &(&1.id == id))

  defp nav_entries, do: IxwayWeb.Layouts.nav_pages()

  ## Options and labels

  # Who a request belongs to, and the work-context content a request carries.
  # An aggregate reader sees them only with the matching disclosure
  # (`AccessPolicy.dimension_disclosure/1`); see `reader_dims/3`.
  @people_dims [:user, :principal]
  # `:repository` is the Outputs page's own spelling of the same work context.
  @content_dims [:work_repository, :repository]

  @doc """
  A page's allowlist narrowed to what its reader may see: the people
  dimensions without `people_read`, the work-context content dimensions
  without `content_read`. Parsing with the narrowed list refuses a URL naming
  a withdrawn dimension as well as hiding its control, and `options_for/2`
  never reads the roster for it.
  """
  @spec reader_dims(dims :: dims(), people? :: boolean(), content? :: boolean()) :: dims()
  def reader_dims(dims, people?, content?) do
    dims
    |> then(&if(people?, do: &1, else: &1 -- @people_dims))
    |> then(&if(content?, do: &1, else: &1 -- @content_dims))
  end

  @doc """
  Assigns `:dims`, `:options`, `:people?` and `:content?` for the socket's
  reader, from the page's full allowlist. Cheap to call at every
  `handle_params`: options are rebuilt only when the reader's disclosure has
  changed since the last call, so a withdrawn grant closes the dimensions at
  the next address without a per-tick read.
  """
  @spec assign_reader_dims(socket :: Phoenix.LiveView.Socket.t(), dims(), Model.entity()) ::
          Phoenix.LiveView.Socket.t()
  def assign_reader_dims(socket, dims, entity) do
    {people?, content?} = AccessPolicy.dimension_disclosure(socket.assigns.current_scope)

    if socket.assigns[:people?] == people? and socket.assigns[:content?] == content? and
         Map.has_key?(socket.assigns, :options) do
      socket
    else
      allowed = reader_dims(dims, people?, content?)

      socket
      |> Phoenix.Component.assign(:people?, people?)
      |> Phoenix.Component.assign(:content?, content?)
      |> Phoenix.Component.assign(:dims, allowed)
      |> Phoenix.Component.assign(:options, options_for(allowed, entity))
    end
  end

  @doc """
  The option list a control draws for a field. Core-declared sources come
  from `Ixway.Query.Model.options/1`; the ones the web layer owns are the
  key names (`:keys`), the models the rollups saw this month (`:models`),
  and the org tree and roster (`:org_units`, `:principals`), whose values
  are ids and so carry the label a reader sees.

  An `:enum` field's values are closed tokens the reader never typed, so
  they arrive here as `{value, label}` pairs with the label humanized
  (`IxwayWeb.Terms`) — the value posted, linked and stored stays the
  token. A `:string` field is left alone: its values are names and ids
  (a model, a backend, a key) where the token *is* what a reader knows it
  by, and title-casing one would be a lie about what is stored.
  """
  @spec options(field :: Model.Field.t()) :: [option()]
  def options(%Model.Field{options: {:source, :keys}}),
    do: Keys.list_keys() |> Enum.map(& &1.name) |> Enum.sort()

  # Depth-first, indented by depth, so a select reads as the tree it is.
  def options(%Model.Field{options: {:source, :org_units}}),
    do: Org.tree() |> flatten_units(0)

  def options(%Model.Field{options: {:source, :principals}}) do
    [{Org.unattributed_value(), Terms.missing(:person)}] ++
      (Org.roster() |> Enum.map(&{&1.principal.id, &1.principal.display_name}))
  end

  # The rollup alone, never the edge hour: the two fold-backed pages mount
  # this list and must not pay a ledger scan for it.
  def options(%Model.Field{options: {:source, :models}}) do
    DateTime.utc_now()
    |> DateTime.add(-30, :day)
    |> Rollups.models_seen()
  end

  def options(%Model.Field{name: name}) when name in @work_context_fields,
    do: [{Filter.unknown_context_value(), missing_context(name)} | WorkContextScope.options(name)]

  def options(%Model.Field{type: :enum} = field) do
    axis = Terms.axis(field)

    field
    |> Model.options()
    |> List.wrap()
    |> Enum.map(fn
      {value, label} -> {value, label}
      value -> {value, Terms.label(axis, value)}
    end)
  end

  def options(%Model.Field{} = field), do: Model.options(field) || []

  @doc """
  `options/1` for a reader: a field the reader's grants hide from the dimension
  allowlist (`reader_dims/3`: a person or repository dimension without
  `people_read` / `content_read`) resolves no roster or content names, so a chip
  for it shows the raw value. A `nil` scope is no reader and resolves nothing.
  """
  @spec reader_options(field :: Model.Field.t(), scope :: term()) :: [option()]
  def reader_options(%Model.Field{name: name} = field, scope) do
    {people?, content?} = AccessPolicy.dimension_disclosure(scope)

    if reader_dims([name], people?, content?) == [name], do: options(field), else: []
  end

  # The missing-context bucket, named by the dimension it is missing from.
  defp missing_context(:work_repository), do: Terms.missing(:repository)
  defp missing_context(:work_project), do: Terms.missing(:project)
  defp missing_context(:work_workspace), do: Terms.missing(:workspace)

  @doc "Session choices from matching requests, with the missing-context bucket retained."
  @spec session_work_context_options(name :: atom(), filter :: Filter.t()) :: [option()]
  def session_work_context_options(name, filter) when name in @work_context_fields,
    do: [
      {Filter.unknown_context_value(), missing_context(name)}
      | WorkContextScope.session_options(name, filter)
    ]

  defp flatten_units(nodes, depth) do
    Enum.flat_map(nodes, fn node ->
      [{node.unit.id, String.duplicate("  ", depth) <> node.unit.name}] ++
        flatten_units(node.children, depth + 1)
    end)
  end

  @doc "The label an option list gives a value, or the value itself when it names none."
  @spec option_label(options :: [option()], value :: term()) :: String.t()
  def option_label(options, value) do
    text = str(value)

    Enum.find_value(options, text, fn
      {^text, label} -> label
      _other -> nil
    end)
  end

  defp option_labels(options, values) when is_list(values),
    do: Enum.map_join(values, ", ", &option_label(options, &1))

  defp option_labels(options, value), do: option_label(options, value)

  @doc """
  The option lists a page's bar needs, keyed by field — resolved once at
  mount, never per render, since two of the sources read Postgres.

  Every `:enum` field is included, not only the ones that draw a control: a
  dim with `control: :none` draws no dropdown but still shows as a chip in
  the scope banner, and the chip reads its label from this map.
  """
  @spec options_for(dims :: dims(), entity :: Model.entity()) :: %{
          optional(atom()) => [option()]
        }
  def options_for(dims, entity) do
    dims
    |> Enum.reject(&(&1 == :window))
    |> Enum.reduce({%{}, %{}}, fn dim, acc ->
      resolve_options(dim, Model.field(entity, dim), acc)
    end)
    |> elem(0)
  end

  defp resolve_options(dim, field, {_resolved, _memo} = acc) do
    if field.control in [:select, :chips] or field.type == :enum,
      do: memoised_options(dim, field, acc),
      else: acc
  end

  # Memoised on the declaration, not the field: `key` and `session.key` are
  # the same `{:source, :keys}` list, and a page that offers a field and the
  # same field through a join would otherwise read the roster twice — and
  # could get two lists that disagree, having read them a moment apart.
  # Every `options/1` clause is chosen by, and reads, only these two.
  defp memoised_options(dim, field, {resolved, memo}) do
    key = {field.type, field.options}

    case Map.fetch(memo, key) do
      {:ok, list} -> {Map.put(resolved, dim, list), memo}
      :error -> put_options(dim, key, options(field), resolved, memo)
    end
  end

  defp put_options(dim, key, list, resolved, memo),
    do: {Map.put(resolved, dim, list), Map.put(memo, key, list)}

  @doc """
  The filter's time range as a phrase for a sentence or a chip: "in the last
  seven days", "in Nov 2026" for an exact calendar month. A scope line takes
  `window_short/1` instead.
  """
  @spec window_label(filter :: Filter.t()) :: String.t()
  def window_label(%Filter{time_range: nil}), do: ""

  def window_label(%Filter{time_range: %{window: window}}) when not is_nil(window),
    do: @window_phrases[window]

  def window_label(%Filter{time_range: range}) do
    case {month_of(range), range} do
      {{first, _last}, _range} -> "in #{IxwayWeb.TimeText.format(first, :month)}"
      {nil, %{from: nil, to: to}} -> "before #{stamp(to)}"
      {nil, %{from: from, to: nil}} -> "since #{stamp(from)}"
      {nil, %{from: from, to: to}} -> "between #{stamp(from)} and #{stamp(to)}"
    end
  end

  @doc """
  A chip's text for one clause and value: "Class ≠ ixway_extraction". An
  option list labels an id-valued field ("Person: Maya", not a UUID). A
  whole `:in`/`:nin` list, as a page context carries it, names each value:
  "Class ≠ ixway_extraction, ixway_classification".
  """
  @spec chip_label(
          field :: Model.Field.t(),
          op :: Filter.op(),
          value :: term(),
          options :: [option()]
        ) :: String.t()
  def chip_label(field, op, value, options \\ [])

  def chip_label(field, op, value, options) when op in [:eq, :in],
    do: "#{field.label}: #{option_labels(options, value)}"

  def chip_label(field, op, value, options) when op in [:neq, :nin],
    do: "#{field.label} ≠ #{option_labels(options, value)}"

  def chip_label(field, :gt, value, _options), do: "#{field.label} > #{str(value)}"
  def chip_label(field, :gte, value, _options), do: "#{field.label} ≥ #{str(value)}"
  def chip_label(field, :lt, value, _options), do: "#{field.label} < #{str(value)}"
  def chip_label(field, :lte, value, _options), do: "#{field.label} ≤ #{str(value)}"

  def chip_label(field, :between, {min, max}, _options),
    do: "#{field.label}: #{str(min) || "…"} – #{str(max) || "…"}"

  def chip_label(field, :contains, value, _options), do: "#{field.label} ~ #{value}"
  def chip_label(field, :starts_with, value, _options), do: "#{field.label}: #{value}…"
  def chip_label(field, :exists, true, _options), do: "#{field.label}: any"

  def chip_label(%{name: name} = field, :exists, false, _options)
      when name in @work_context_fields,
      do: "#{field.label}: Unknown"

  def chip_label(field, :exists, false, _options), do: "#{field.label}: none"

  @doc "A time stamp as a heading or chip prints it: `IxwayWeb.TimeText`'s `:minute` form."
  @spec stamp(DateTime.t()) :: String.t()
  def stamp(%DateTime{} = dt), do: IxwayWeb.TimeText.format(dt, :minute)
end
