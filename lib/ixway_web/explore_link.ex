defmodule IxwayWeb.ExploreLink do
  @moduledoc """
  "Open in Data Explorer" from a dashboard: the question a page's table answers,
  handed to `/explore` as a spec over the page's own window and chips.

  A Cost page answers a fixed question; the reader who wants one more
  dimension, or the rows as CSV, used to rebuild the filter by hand on
  `/explore`. The link lands there already asked — `?spec=` is how Ask's
  citations arrive too, and it runs through the same parse, plan and scope
  as a typed question.

  The query surface caps a window at `query.max_window_days` (90 by
  default, ADR-0080) and refuses an unbounded one on the ledger. A page may
  still show a wider range, so the link says when the page's window will
  not open there rather than landing the reader on a refusal.

  A panel's question is not always over the page's own entity — Insights
  filters sessions but counts turns, Composition filters requests but sums
  attributions. `retarget/2` moves the filter onto the entity the spec asks
  about and names every clause that has no field there. Such a clause is
  never dropped quietly: a link whose spec would lose part of the page's
  filter is inert and says which part, for the same reason a too-wide
  window is — the number on the other side would not be the one on this
  page.
  """

  use Phoenix.Component
  use IxwayWeb, :verified_routes

  import IxwayWeb.CoreComponents, only: [icon: 1]

  alias Ixway.Operator.Settings
  alias Ixway.Query.{Filter, Model}

  @doc "The `/explore` path that opens on and runs `spec`."
  @spec href(spec :: map()) :: String.t()
  def href(spec) when is_map(spec), do: ~p"/explore?#{[spec: Jason.encode!(spec)]}"

  @doc """
  A wire spec over `filter`'s window and clauses: `group_by` and
  `aggregate` in the wire form `Ixway.Query.Spec.parse/1` reads.
  """
  @spec spec(filter :: Filter.t(), group_by :: [term()], aggregate :: [map()], extra :: map()) ::
          map()
  def spec(%Filter{} = filter, group_by, aggregate, extra \\ %{}) do
    filter_map = Filter.to_map(filter)

    %{
      "from" => Atom.to_string(filter.entity || :requests),
      "group_by" => group_by,
      "aggregate" => aggregate,
      "shape" => "table"
    }
    |> put_present("time_range", filter_map["time_range"])
    |> put_present("where", filter_map["where"])
    |> Map.merge(extra)
  end

  @doc """
  `filter` moved onto `entity`, and the fields of the clauses that could not
  come with it — a field `entity` cannot be queried by, either because it
  has no such name or because its view carries no column for it (the rule
  `Ixway.Query.Spec` applies to a group key). The window always carries;
  every entity with a time field reads it the same way.
  """
  @spec retarget(filter :: Filter.t(), entity :: Model.entity()) :: {Filter.t(), [atom()]}
  def retarget(%Filter{} = filter, entity) do
    dropped = filter |> Filter.fields() |> Enum.reject(&queryable?(entity, &1))
    {Enum.reduce(dropped, %{filter | entity: entity}, &Filter.drop(&2, &1)), dropped}
  end

  defp queryable?(entity, field) do
    case Model.resolve_field(entity, Atom.to_string(field)) do
      nil ->
        false

      resolved ->
        Map.has_key?(Model.view(entity).columns, resolved.name) or
          Model.join_of(entity, resolved.name) != nil
    end
  end

  @doc """
  Whether the filter's window fits the query surface: `:ok`, or
  `{:too_wide, max_days}` for a range past the cap or with no lower bound.
  """
  @spec fit(filter :: Filter.t(), now :: DateTime.t()) :: :ok | {:too_wide, pos_integer()}
  def fit(%Filter{} = filter, now \\ DateTime.utc_now()) do
    max_days = Settings.value!("query.max_window_days")

    case Filter.time_bounds(filter, now) do
      {nil, _to} ->
        {:too_wide, max_days}

      {from, to} ->
        if DateTime.diff(to || now, from, :day) > max_days, do: {:too_wide, max_days}, else: :ok
    end
  end

  @doc """
  The link, or — when the page's window will not fit the query surface, or
  part of its filter has no counterpart on the spec's entity — the same
  words, inert, saying why.
  """
  attr :id, :string, required: true
  attr :filter, Filter, required: true, doc: "the page's filter; its window decides the fit"
  attr :spec, :map, required: true
  attr :label, :string, default: "Open in Data Explorer"

  attr :dropped, :list,
    default: [],
    doc: "fields `retarget/2` could not carry; any makes the link inert"

  @spec explore_link(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def explore_link(assigns) do
    assigns = assign(assigns, :fit, fit(assigns.filter))

    ~H"""
    <span
      :if={@dropped != []}
      id={@id}
      class="inline-flex cursor-not-allowed items-center gap-1 text-xs text-base-content/40"
      title={"Data Explorer cannot narrow this question by #{field_list(@dropped)}, so it would not match this page. Remove that filter to open it there."}
    >
      <.icon name="hero-magnifying-glass" class="size-3.5" />{@label} (filter on {field_list(@dropped)} does not carry)
    </span>
    <.link
      :if={@dropped == [] and @fit == :ok}
      id={@id}
      navigate={href(@spec)}
      class="link link-hover inline-flex items-center gap-1 text-xs"
      title="Ask this question in Data Explorer, over this window and filter"
    >
      <.icon name="hero-magnifying-glass" class="size-3.5" />{@label}
    </.link>
    <span
      :if={@dropped == [] and @fit != :ok}
      id={@id}
      class="inline-flex cursor-not-allowed items-center gap-1 text-xs text-base-content/40"
      title={"Data Explorer and its exports cover at most #{elem(@fit, 1)} days. Pick a shorter window to open this there."}
    >
      <.icon name="hero-magnifying-glass" class="size-3.5" />{@label} (over {elem(@fit, 1)} days)
    </span>
    """
  end

  defp field_list(fields),
    do: Enum.map_join(fields, ", ", &(&1 |> Atom.to_string() |> String.replace("_", " ")))

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
