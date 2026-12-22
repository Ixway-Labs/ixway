defmodule IxwayWeb.SpendLive.Links do
  @moduledoc "Filter-preserving spend drills and empty states shared by panels and chart data."

  alias Ixway.Org
  alias Ixway.Query.Filter
  alias IxwayWeb.{Drill, Filters}

  @doc "Narrows the current scope to a repository value or to rows without that value."
  @spec work_context_href(filter :: Filter.t(), dimension :: atom(), value :: String.t() | nil) ::
          String.t()
  def work_context_href(filter, dimension, value) do
    leaf = if is_nil(value), do: {dimension, :exists, false}, else: {dimension, :eq, value}
    Filters.link("/spend", Filter.put(filter, leaf), elem(IxwayWeb.SpendLive.filter_spec(), 1))
  end

  # The drill-down: this row's slice of /composition, over this page's
  # window and clauses — it used to drop the window, so a 30-day figure
  # opened a week's composition. The row's own model and backend replace
  # any the page carries, since the row is the finer cut; the backend rides
  # along when the row names one, because "claude-fable-5 via anthropic"
  # and the same model via a local translation leg are different
  # compositions.
  @doc "Opens composition for this model and backend without losing the selected time window."
  @spec composition_href(row :: map(), filter :: Filter.t(), reader :: map() | nil) ::
          String.t() | nil
  def composition_href(row, filter, reader) do
    filter =
      filter
      |> Filter.drop(:model)
      |> Filter.drop(:backend)
      |> Filter.put({:model, :eq, row.model})

    filter =
      if row.backend_id, do: Filter.put(filter, {:backend, :eq, row.backend_id}), else: filter

    Drill.to({:composition, filter}, %{via: :spend, reader: reader})
  end

  # The budget window is absolute — this month, this week — so the drill
  # carries it as one, from the window's start.
  @doc "Opens a key’s request ledger at the start of its absolute budget window."
  @spec burndown_href(row :: map(), reader :: map() | nil) :: String.t() | nil
  def burndown_href(%{name: name, window_start: from}, reader) do
    Drill.to(
      {:requests, Filter.put(Filter.new(:requests), {:key, :eq, name})},
      %{window: %{from: from, to: nil}, via: :spend, reader: reader}
    )
  end

  # The person behind a budgeted key, over the same budget window.
  @doc "Opens the owner of a budgeted key over the same budget window."
  @spec burndown_person_href(row :: map(), reader :: map() | nil) :: String.t() | nil
  def burndown_person_href(%{owner: %{id: id}, window_start: from}, reader),
    do: Drill.to({:principal, id}, %{via: :spend, window: %{from: from, to: nil}, reader: reader})

  @doc "Opens the selected principal or the unattributed share of the current window."
  @spec person_href(row :: map(), filter :: Filter.t(), reader :: map() | nil) :: String.t() | nil
  def person_href(row, filter, reader) do
    Drill.to(
      {:principal, row.value || Org.unattributed_value()},
      %{via: :spend, window: filter.time_range, reader: reader}
    )
  end

  # Why a table on this page is empty, and its title (`IxwayWeb.Filters.empty_reason/2`).
  @doc "Classifies the absence of matching spend for the selected filters."
  @spec empty_reason(filter :: Filter.t()) :: atom()
  def empty_reason(filter),
    do: Filters.empty_reason(filter, elem(IxwayWeb.SpendLive.filter_spec(), 1))

  @doc "Names the empty population in the current filter window."
  @spec empty_title(filter :: Filter.t(), noun :: String.t()) :: String.t()
  def empty_title(filter, noun),
    do: Filters.empty_title(filter, elem(IxwayWeb.SpendLive.filter_spec(), 1), noun)
end
