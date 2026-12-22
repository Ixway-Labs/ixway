defmodule Ixway.Org.Import.Document do
  @moduledoc """
  An organization import document: the units and people a producer asserts,
  normalized from a CSV or JSON file (ADR-0275).

  Parsing is pure and does not consult the database. A file that cannot be
  read as either format at all is `{:error, reason}`. A readable file whose
  rows break a rule parses to a document whose `errors` name each row (`line
  4` for CSV, where the header is line 1; `people[3]` for JSON) and its
  reason, so a preview can show every problem at once.

  A unit path is unit names joined by `/`. It is stored both as the names
  (which a created unit is named by) and as the slugged path that
  `Ixway.Org.Unit` materializes, which is what an existing unit matches on.
  """

  alias Ixway.Capabilities.CSV
  alias Ixway.Org.Principal
  alias Ixway.Org.Unit

  @max_bytes 2_097_152
  @max_rows 5_000
  @max_depth 16
  @json_format "ixway.organization"
  @csv_columns ~w(unit_path unit_kind person_name person_kind email_or_handle external_ref full_list)
  @json_root ~w(format version effective_from units people)
  @json_unit ~w(path kind full_list)
  @json_person ~w(name kind unit email handle external_ref)

  @type unit_decl :: %{
          at: String.t(),
          path: String.t(),
          names: [String.t()],
          kind: String.t() | nil,
          full_list: boolean() | nil
        }
  @type person :: %{
          at: String.t(),
          name: String.t(),
          kind: String.t(),
          unit: String.t(),
          email: String.t() | nil,
          handle: String.t() | nil,
          external_ref: String.t() | nil
        }
  @type row_error :: %{at: String.t(), reason: String.t()}
  @type t :: %__MODULE__{
          format: :csv | :json,
          digest: String.t(),
          effective_from: DateTime.t() | nil,
          units: [unit_decl()],
          people: [person()],
          errors: [row_error()]
        }

  defstruct format: nil, digest: nil, effective_from: nil, units: [], people: [], errors: []

  @doc "The CSV header columns, in their documented order. Only `unit_path` is required."
  @spec csv_columns() :: [String.t()]
  def csv_columns, do: @csv_columns

  @doc "The largest file accepted, in bytes."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  Parses `bytes` as `:csv` or `:json`. Returns `{:error, reason}` only when
  the file as a whole is unreadable; row problems land in `errors`.
  """
  @spec parse(bytes :: binary(), format :: :csv | :json) :: {:ok, t()} | {:error, String.t()}
  def parse(bytes, _format) when byte_size(bytes) > @max_bytes,
    do: {:error, "the file is larger than #{div(@max_bytes, 1_048_576)} MB"}

  def parse(bytes, format) when is_binary(bytes) do
    if String.valid?(bytes),
      do: parse_valid(bytes, format),
      else: {:error, "the file is not UTF-8 text"}
  end

  @doc "Picks the format from a file name's extension."
  @spec format_for(path :: String.t()) :: {:ok, :csv | :json} | {:error, String.t()}
  def format_for(path) do
    case path |> Path.extname() |> String.downcase() do
      ".csv" -> {:ok, :csv}
      ".json" -> {:ok, :json}
      other -> {:error, "unknown file type #{inspect(other)}; use .csv or .json"}
    end
  end

  defp parse_valid(bytes, :csv), do: bytes |> CSV.parse() |> from_csv(digest(bytes))

  defp parse_valid(bytes, :json) do
    case Jason.decode(bytes) do
      {:ok, map} when is_map(map) -> from_json(map, digest(bytes))
      {:ok, _} -> {:error, "the JSON document must be an object"}
      {:error, _} -> {:error, "the file is not valid JSON"}
    end
  end

  ## CSV

  defp from_csv({[], []}, _digest), do: {:error, "the file is empty"}

  defp from_csv({header, rows}, digest) do
    header = Enum.map(header, &(&1 |> String.trim() |> String.downcase()))

    cond do
      "unit_path" not in header ->
        {:error, "the header has no unit_path column"}

      (unknown = header -- @csv_columns) != [] ->
        {:error, "unknown column #{Enum.join(unknown, ", ")}"}

      length(header) != length(Enum.uniq(header)) ->
        {:error, "a column appears twice in the header"}

      length(rows) > @max_rows ->
        {:error, "the file has more than #{@max_rows} rows"}

      true ->
        rows
        |> Enum.with_index(2)
        |> Enum.reject(fn {fields, _line} -> Enum.all?(fields, &(String.trim(&1) == "")) end)
        |> Enum.map(fn {fields, line} -> {"line #{line}", csv_row(header, fields)} end)
        |> collect(%__MODULE__{format: :csv, digest: digest})
    end
  end

  defp csv_row(header, fields) do
    row = header |> Enum.zip(fields ++ List.duplicate("", length(header))) |> Map.new()
    get = &blank_to_nil(Map.get(row, &1))
    {email, handle} = email_or_handle(get.("email_or_handle"))

    %{
      unit: get.("unit_path"),
      unit_kind: get.("unit_kind"),
      full_list: get.("full_list"),
      name: get.("person_name"),
      kind: get.("person_kind"),
      email: email,
      handle: handle,
      external_ref: get.("external_ref")
    }
  end

  defp email_or_handle(nil), do: {nil, nil}

  defp email_or_handle(value) do
    if String.contains?(value, "@"), do: {value, nil}, else: {nil, value}
  end

  ## JSON

  defp from_json(map, digest) do
    with :ok <- json_header(map),
         {:ok, effective_from} <- json_effective_from(map["effective_from"]),
         {:ok, units} <- json_list(map, "units"),
         {:ok, people} <- json_list(map, "people") do
      unit_rows =
        units
        |> Enum.with_index()
        |> Enum.map(fn {u, i} -> {"units[#{i}]", json_unit(u)} end)

      person_rows =
        people
        |> Enum.with_index()
        |> Enum.map(fn {p, i} -> {"people[#{i}]", json_person(p)} end)

      collect(unit_rows ++ person_rows, %__MODULE__{
        format: :json,
        digest: digest,
        effective_from: effective_from
      })
    end
  end

  defp json_header(map) do
    cond do
      (unknown = Map.keys(map) -- @json_root) != [] ->
        {:error, "unknown field #{Enum.join(Enum.sort(unknown), ", ")}"}

      map["format"] != @json_format ->
        {:error, ~s(the format must be "#{@json_format}")}

      map["version"] != 1 ->
        {:error, "the version must be 1"}

      true ->
        :ok
    end
  end

  defp json_effective_from(nil), do: {:ok, nil}

  defp json_effective_from(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> {:ok, at}
      _ -> {:error, "effective_from must be an ISO 8601 time with an offset"}
    end
  end

  defp json_effective_from(_), do: {:error, "effective_from must be a string"}

  defp json_list(map, key) do
    case Map.get(map, key, []) do
      list when is_list(list) and length(list) <= @max_rows -> {:ok, list}
      list when is_list(list) -> {:error, "#{key} has more than #{@max_rows} entries"}
      _ -> {:error, "#{key} must be a list"}
    end
  end

  defp json_unit(%{} = u) do
    with :ok <- known_keys(u, @json_unit) do
      %{
        unit: string_field(u, "path"),
        unit_kind: string_field(u, "kind"),
        full_list: Map.get(u, "full_list"),
        name: nil,
        kind: nil,
        email: nil,
        handle: nil,
        external_ref: nil
      }
    end
  end

  defp json_unit(_), do: {:error, "a unit must be an object"}

  defp json_person(%{} = p) do
    with :ok <- known_keys(p, @json_person) do
      %{
        unit: string_field(p, "unit"),
        unit_kind: nil,
        full_list: nil,
        name: string_field(p, "name") || {:error, "name is required"},
        kind: string_field(p, "kind"),
        email: string_field(p, "email"),
        handle: string_field(p, "handle"),
        external_ref: string_field(p, "external_ref")
      }
    end
  end

  defp json_person(_), do: {:error, "a person must be an object"}

  defp known_keys(map, keys) do
    case Map.keys(map) -- keys do
      [] -> :ok
      unknown -> {:error, "unknown field #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp string_field(map, key) do
    case Map.get(map, key) do
      nil -> nil
      value when is_binary(value) -> blank_to_nil(value)
      _ -> {:error, "#{key} must be a string"}
    end
  end

  ## Shared row validation

  # Each raw row is validated into a unit declaration and an optional person,
  # then unit declarations for one path are merged: a second row may repeat a
  # kind or a full_list value but not contradict it.
  defp collect(rows, document) do
    {units, people, errors} = Enum.reduce(rows, {%{}, [], []}, &collect_row/2)

    {:ok,
     %{
       document
       | units: units |> Map.values() |> Enum.sort_by(&{length(&1.names), &1.path}),
         people: Enum.reverse(people),
         errors: Enum.reverse(errors)
     }}
  end

  defp collect_row({at, raw}, {units, people, errors}) do
    with {:ok, decl, person} <- validate_row(at, raw),
         {:ok, units} <- merge_unit(units, decl) do
      {units, maybe_prepend(people, person), errors}
    else
      {:error, reason} -> {units, people, [%{at: at, reason: reason} | errors]}
    end
  end

  defp maybe_prepend(list, nil), do: list
  defp maybe_prepend(list, item), do: [item | list]

  defp merge_unit(units, decl) do
    case Map.fetch(units, decl.path) do
      :error ->
        {:ok, Map.put(units, decl.path, decl)}

      {:ok, seen} ->
        with {:ok, kind} <- agree(seen.kind, decl.kind, "unit_kind", seen.at),
             {:ok, full_list} <- agree(seen.full_list, decl.full_list, "full_list", seen.at) do
          {:ok, Map.put(units, decl.path, %{seen | kind: kind, full_list: full_list})}
        end
    end
  end

  defp agree(nil, new, _field, _at), do: {:ok, new}
  defp agree(old, nil, _field, _at), do: {:ok, old}
  defp agree(same, same, _field, _at), do: {:ok, same}

  defp agree(old, new, field, at),
    do: {:error, "#{field} #{inspect(new)} contradicts #{inspect(old)} on #{at}"}

  defp validate_row(_at, {:error, reason}), do: {:error, reason}

  defp validate_row(at, raw) do
    with {:ok, raw} <- no_field_errors(raw),
         {:ok, names} <- unit_names(raw.unit),
         {:ok, unit_kind} <- unit_kind(raw.unit_kind),
         {:ok, full_list} <- full_list(raw.full_list),
         {:ok, person} <- person(at, raw, names) do
      path = Enum.map_join(names, &("/" <> Unit.slug(&1)))
      decl = %{at: at, path: path, names: names, kind: unit_kind, full_list: full_list}
      {:ok, decl, person && Map.put(person, :unit, path)}
    end
  end

  defp no_field_errors(raw) do
    case Enum.find(Map.values(raw), &match?({:error, _}, &1)) do
      nil -> {:ok, raw}
      error -> error
    end
  end

  defp unit_names(nil), do: {:error, "a unit path is required"}

  defp unit_names(path) do
    names = path |> String.trim_leading("/") |> String.split("/") |> Enum.map(&String.trim/1)

    cond do
      Enum.any?(names, &(&1 == "")) -> {:error, "unit_path #{inspect(path)} has an empty name"}
      length(names) > @max_depth -> {:error, "unit_path is deeper than #{@max_depth} units"}
      bad = Enum.find(names, &(not text?(&1))) -> {:error, "unit name #{inspect(bad)} is invalid"}
      true -> {:ok, names}
    end
  end

  defp unit_kind(nil), do: {:ok, nil}

  defp unit_kind(kind) do
    kind = String.downcase(kind)

    if kind in Unit.kinds(),
      do: {:ok, kind},
      else: {:error, "unit_kind must be one of #{Enum.join(Unit.kinds(), ", ")}"}
  end

  defp full_list(value) when is_boolean(value) or is_nil(value), do: {:ok, value}

  defp full_list(value) when is_binary(value) do
    case String.downcase(value) do
      v when v in ~w(true yes y 1) -> {:ok, true}
      v when v in ~w(false no n 0) -> {:ok, false}
      _ -> {:error, "full_list must be true or false"}
    end
  end

  defp full_list(_), do: {:error, "full_list must be true or false"}

  defp person(_at, %{name: nil} = raw, _names) do
    if Enum.any?([raw.kind, raw.email, raw.handle, raw.external_ref]),
      do: {:error, "person fields are set but person_name is empty"},
      else: {:ok, nil}
  end

  defp person(at, raw, _names) do
    kind = if raw.kind, do: String.downcase(raw.kind), else: "human"

    case person_problem(raw, kind) do
      nil ->
        {:ok,
         %{
           at: at,
           name: raw.name,
           kind: kind,
           email: raw.email,
           handle: raw.handle,
           external_ref: raw.external_ref
         }}

      reason ->
        {:error, reason}
    end
  end

  defp person_problem(raw, kind) do
    identifiers = [raw.email, raw.handle, raw.external_ref]

    cond do
      not text?(raw.name) ->
        "person_name is invalid"

      kind not in Principal.kinds() ->
        "person_kind must be one of #{Enum.join(Principal.kinds(), ", ")}"

      Enum.all?(identifiers, &is_nil/1) ->
        "a person needs an external_ref, an email or a handle to be matched again"

      bad = Enum.find(identifiers, &(&1 && not text?(&1))) ->
        "#{inspect(bad)} is invalid"

      true ->
        nil
    end
  end

  defp text?(value),
    do:
      is_binary(value) and byte_size(value) in 1..255 and
        not Regex.match?(~r/[\x00-\x1f\x7f]/, value)

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
