defmodule IxwayWeb.ListState do
  @moduledoc """
  A list page's sort and position, read from and written to its URL.

  The filter says *which* rows a list shows; this says where in them the reader
  is: the column they sorted by and the page they reached. Both are in the
  address so that opening a row and coming back — by the browser's Back, by a
  reload, or by an entity page's `← Origin` link — lands the reader on the
  same rows in the same order, not on page one of the default sort.

  The params are `sort`, `dir`, `page` and `per_page`, all reserved by
  `IxwayWeb.Filters`, so the filter codec never reads them as a dimension. A
  value equal to the page's default is left out of the address, and a value the
  page does not offer reads as the default rather than raising: the URL is
  typed by hand as often as it is followed.

  It is still the origin's state. `IxwayWeb.Drill` carries none of it to the
  target, and `IxwayWeb.Filters.view_params/3` keeps none of it in a saved
  view; it only rides the origin's own address.
  """

  alias IxwayWeb.Pagination
  alias Plug.Conn.Query

  @type sort :: {atom(), :asc | :desc}

  @keys ~w(sort dir page per_page)

  @doc "The params this module owns."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc """
  The URL's params without the list state, which is what a page compares to
  tell a re-sort or a page turn from a change of filter.
  """
  @spec base(params :: map()) :: map()
  def base(params) when is_map(params), do: Map.drop(params, @keys)

  @doc """
  Reads the sort and the page from `params`.

  `fields` are the sortable columns; a `sort` naming anything else, or a `dir`
  other than `asc`/`desc`, falls back to `default`. `paging` is the page's
  starting state, whose own option list decides which `per_page` values are
  real.
  """
  @spec parse(params :: map(), fields :: [atom()], default :: sort(), paging :: Pagination.t()) ::
          {sort(), Pagination.t()}
  def parse(params, fields, {_field, _dir} = default, paging) when is_map(params) do
    {parse_sort(params, fields, default), parse_paging(params, paging)}
  end

  defp parse_sort(%{"sort" => field} = params, fields, {_field, default_dir} = default)
       when is_binary(field) do
    case Enum.find(fields, &(Atom.to_string(&1) == field)) do
      nil -> default
      found -> {found, parse_dir(params["dir"], default_dir)}
    end
  end

  defp parse_sort(_params, _fields, default), do: default

  defp parse_dir("asc", _default), do: :asc
  defp parse_dir("desc", _default), do: :desc
  defp parse_dir(_other, default), do: default

  defp parse_paging(params, paging) do
    paging
    |> put_size(params["per_page"])
    |> put_page(params["page"])
  end

  defp put_size(%{options: options} = paging, value) when is_binary(value) do
    size =
      case value do
        "all" -> :all
        other -> parse_int(other)
      end

    if size in options, do: %{paging | per_page: size}, else: paging
  end

  defp put_size(paging, _value), do: paging

  defp put_page(paging, value) when is_binary(value), do: Pagination.to_page(paging, value)
  defp put_page(paging, _value), do: paging

  defp parse_int(value) do
    case Integer.parse(value) do
      {number, ""} -> number
      _other -> nil
    end
  end

  @doc """
  The params for a sort and a page, leaving out whatever equals the default,
  so an untouched list keeps a clean address.
  """
  @spec encode(sort :: sort(), paging :: Pagination.t(), defaults :: {sort(), Pagination.t()}) ::
          map()
  def encode({field, dir} = sort, paging, {default_sort, default_paging}) do
    %{}
    |> put_unless(sort != default_sort, "sort", Atom.to_string(field))
    |> put_unless(sort != default_sort, "dir", Atom.to_string(dir))
    |> put_unless(paging.per_page != default_paging.per_page, "per_page", size(paging.per_page))
    |> put_unless(paging.page != 1, "page", Integer.to_string(paging.page))
  end

  defp put_unless(map, true, key, value), do: Map.put(map, key, value)
  defp put_unless(map, false, _key, _value), do: map

  defp size(:all), do: "all"
  defp size(n) when is_integer(n), do: Integer.to_string(n)

  @doc "`path` with `params` as its query string, or bare when there are none."
  @spec path(path :: String.t(), params :: map()) :: String.t()
  def path(path, params) when params == %{}, do: path
  def path(path, params), do: path <> "?" <> Query.encode(params)
end
