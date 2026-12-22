defmodule IxwayWeb.SavedViews do
  @moduledoc """
  The web side of saved views (ADR-0217): which pages can be saved, how a
  view is turned back into an address, and what the header lists.

  ## Which pages

  A page can be saved when it is a navigation page
  (`IxwayWeb.Layouts.nav_pages/0`) whose route is a LiveView that reads its
  filter through the codec, i.e. exports `filter_spec/0`. The mapping is
  resolved through the router, as `IxwayWeb.AskContext` resolves a location,
  so it is never a second hand-written list. Entity pages have path
  parameters and are no navigation page; Explore exports no spec. Neither
  can be saved.

  ## What is stored

  `params/2` is the page's own codec with the window forced explicit and its
  defaults in force left out (`IxwayWeb.Filters.view_params/3`). A view's
  address (`address/1`) is the page's current path and those params, so a
  page whose path moves keeps its views; a page that no longer exists leaves
  them listed as "Page removed".

  ## The header

  The dashboard session assigns the result of `header/1` to its shell. Saving,
  renaming or deleting a view updates the menu alongside the page's list.
  """

  alias Ixway.Query.{Filter, Model}
  alias Ixway.SavedViews.SavedView
  alias IxwayWeb.{Filters, Layouts, Router}
  alias Plug.Conn.Query

  @session :require_authenticated_user
  @header_limit 12

  @type page :: %{
          id: atom(),
          label: String.t(),
          path: String.t(),
          module: module(),
          space: :me | :org | :gateway | nil,
          spec: {Filters.dims(), Filters.opts()}
        }

  @type item :: %{
          id: String.t(),
          name: String.t(),
          page_label: String.t(),
          place: String.t(),
          window: String.t(),
          href: String.t() | nil,
          updated_at: DateTime.t()
        }

  @doc "Every page a view can be saved on, in navigation order."
  @spec pages() :: [page()]
  def pages do
    for entry <- Layouts.nav_pages(),
        page = resolve(entry),
        not is_nil(page),
        uniq: true,
        do: page
  end

  @doc "The saveable page with nav id `id` (an atom or its string), or `nil`."
  @spec page(id :: atom() | String.t() | nil) :: page() | nil
  def page(nil), do: nil
  def page(id) when is_atom(id), do: Enum.find(pages(), &(&1.id == id))

  def page(id) when is_binary(id),
    do: Enum.find(pages(), &(Atom.to_string(&1.id) == alias_of(id)))

  # A page that became part of another: its stored views open on the page
  # that took it over, with the params that select what it was.
  @moved %{"repetition" => {"debt", %{"method" => "repeats", "window" => "week"}}}

  defp alias_of(id), do: @moved |> Map.get(id, {id, %{}}) |> elem(0)

  defp moved_params(id, params),
    do: @moved |> Map.get(id, {id, %{}}) |> elem(1) |> Map.merge(params)

  # A page with more than one codec (`filter_spec_for/1`) reads the one its
  # params name; every other page has the single spec resolved with it.
  defp spec(%{module: module, spec: spec}, params) do
    if function_exported?(module, :filter_spec_for, 1),
      do: module.filter_spec_for(params),
      else: spec
  end

  @doc "The page a stored view opens on among `pages`, following a page that moved."
  @spec page_of(view :: SavedView.t(), pages :: [page()]) :: page() | nil
  def page_of(%SavedView{page: id}, pages),
    do: Enum.find(pages, &(Atom.to_string(&1.id) == alias_of(id)))

  @doc "The saveable page a LiveView module renders, or `nil`."
  @spec page_for(module :: module()) :: page() | nil
  def page_for(module), do: Enum.find(pages(), &(&1.module == module))

  defp resolve(%{id: id, label: label, path: path}) do
    with %{phoenix_live_view: {module, _action, _opts, %{name: @session}}, path_params: params}
         when map_size(params) == 0 <- Phoenix.Router.route_info(Router, "GET", path, nil),
         true <- Code.ensure_loaded?(module) and function_exported?(module, :filter_spec, 0) do
      %{
        id: id,
        label: label,
        path: path,
        module: module,
        space: Layouts.space_of(id),
        spec: module.filter_spec()
      }
    else
      _not_saveable -> nil
    end
  end

  @doc "The params a view of `page` keeps for a URL's `params` (`Filters.view_params/3`)."
  @spec params(page :: page(), url_params :: map()) :: map()
  def params(page, url_params) do
    {dims, opts} = spec(page, url_params)
    Filters.view_params(url_params, dims, opts)
  end

  @doc "What the page's codec ignored in `url_params`: listed as not saved."
  @spec ignored(page :: page(), url_params :: map()) :: [map()]
  def ignored(page, url_params) do
    {dims, opts} = spec(page, url_params)
    Filters.parse(url_params, dims, opts).invalid
  end

  @doc "A view's address on its page, or `nil` when the page no longer exists."
  @spec address(view :: SavedView.t()) :: String.t() | nil
  def address(%SavedView{page: id, params: params}) do
    case page(id) do
      nil -> nil
      page -> href(page.path, moved_params(id, params))
    end
  end

  defp href(path, params) when map_size(params) == 0, do: path
  defp href(path, params), do: path <> "?" <> Query.encode(params)

  @doc "The filter a view's params read as on `page`."
  @spec filter(page :: page(), params :: map()) :: Filter.t()
  def filter(page, params) do
    {dims, opts} = spec(page, params)
    Filters.parse(params, dims, opts)
  end

  @doc "A view's window in a list's short form: `7d`, `this month`, or `—` for none."
  @spec window_short(page :: page() | nil, params :: map()) :: String.t()
  def window_short(nil, _params), do: "—"

  def window_short(page, params) do
    case filter(page, params) do
      %Filter{time_range: nil} -> "—"
      filter -> Filters.window_short(filter)
    end
  end

  @doc """
  How a view's window behaves, for the save dialog: a preset re-resolves
  whenever the view opens, an absolute range stays fixed.
  """
  @spec window_description(filter :: Filter.t()) :: String.t()
  def window_description(%Filter{time_range: nil}), do: "None: this page reads no window."

  def window_description(%Filter{time_range: %{window: window}} = filter)
      when not is_nil(window),
      do: "#{String.capitalize(Filters.window_label(filter))}, counted from when the view opens"

  def window_description(%Filter{} = filter),
    do: "#{String.capitalize(Filters.window_label(filter))}, fixed"

  @doc "The chips a view's filter draws, as their labels."
  @spec chips(page :: page(), params :: map(), scope :: term()) :: [String.t()]
  def chips(%{spec: {_dims, opts}} = page, params, scope \\ nil) do
    filter = filter(page, params)
    defaults = Keyword.get(opts, :defaults, [])

    for {field_name, op, value} = leaf <- Filter.clauses(filter),
        leaf not in defaults,
        field = Model.field(filter.entity, field_name),
        not is_nil(field),
        do: Filters.chip_label(field, op, value, Filters.reader_options(field, scope))
  end

  @doc "Whether the page applies a default the view leaves in force."
  @spec defaults_in_force?(page :: page(), params :: map()) :: boolean()
  def defaults_in_force?(%{spec: {_dims, opts}} = page, params) do
    defaults = Keyword.get(opts, :defaults, [])
    defaults != [] and Enum.any?(defaults, &(&1 in Filter.clauses(filter(page, params))))
  end

  @doc """
  One view as a list row: name, page, window and address. Pass `pages/0`'s
  result when listing many, so the routes resolve once.
  """
  @spec item(view :: SavedView.t(), pages :: [page()]) :: item()
  def item(%SavedView{} = view, pages \\ pages()) do
    page = Enum.find(pages, &(Atom.to_string(&1.id) == alias_of(view.page)))
    params = moved_params(view.page, view.params)

    %{
      id: view.id,
      name: view.name,
      page_label: if(page, do: page.label, else: "Page removed"),
      place: place(page),
      window: window_short(page, params),
      href: page && href(page.path, params),
      updated_at: view.updated_at
    }
  end

  # Where a view opens, as a menu says it: Personal's pages share names with
  # the organization's (Sessions, Requests), so they carry their space.
  defp place(nil), do: "Page removed"
  defp place(%{space: :me, label: label}), do: "Personal › " <> label
  defp place(%{label: label}), do: label

  @doc "The links and total shown in the current reader's saved views menu."
  @spec header(views :: [SavedView.t()]) :: %{items: [item()], total: non_neg_integer()}
  def header(views) do
    pages = pages()

    %{
      items: views |> Enum.take(@header_limit) |> Enum.map(&item(&1, pages)),
      total: length(views)
    }
  end
end
