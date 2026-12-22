defmodule Ixway.Shape.Families.Sampling do
  @moduledoc """
  Sampling — the SmartCrusher-class lossy family.

  A large JSON array, an object carrying one, or a long text block keeps a
  planned subset of its elements and ends with a sentinel carrying the
  marker that redeems, through `ixway_retrieve`, to the exact bytes
  replaced. Where the lossless `json_array` family needs five or more
  *uniform* records and folds nothing else, this one takes any list of
  more than eight elements — the API and database tool output the
  would-compress estimate found behind `json_object`, and the wrapped arrays
  Claude Code's `<system-reminder>` suffix turns into `:text`.

  ## The keep-set planner, from Headroom

  The statistical core of SmartCrusher (`crates/headroom-core/src/
  transforms/smart_crusher/`, Apache-2.0 — see NOTICE), as a deterministic
  function of the elements:

  1. **Exact duplicates collapse** to their first occurrence.
  2. **Must-keep** elements are unioned first and never pruned, however
     far past the budget they take the result: any element whose text
     carries one of twelve error keywords; **structural outliers** — a
     record with a field fewer than 20% of records have, or a value of a
     common field outside the top values that cover 80% of it (Headroom's
     enum rule: 2..50 distinct values, at most five in the top set);
     **numeric anomalies** — a number, or a numeric field, beyond two
     standard deviations of its column; and the neighbours of a
     **change point**, where a numeric series jumps by more than two
     standard deviations.
  3. The rest of a 15-element budget is head (30%), tail (15%) and an even
     stride over the middle.

  Not ported, on purpose: the query-relevance scorer, the feedback loop
  (TOIN) and the adaptive-K knee search, each of which makes the output
  depend on something other than the block. The budget is fixed.

  ## Output

  Kept elements verbatim, in original order, original shape, then one
  sentinel: for records, `{"_ixway_elided": N, "retrieve": <notice>}`;
  for anything else the notice string. An object keeps every other member
  and has its largest qualifying array sampled in place. A text block
  samples lines and renders like `extractive_text` — each dropped run as
  an elision notice, the marker notice last. JSON is re-encoded compactly;
  that is lossy anyway, and the marker is the way back.

  Floors and protections are the extractive family's: a target of at
  least #{1024} bytes, never a block already carrying a marker, never a
  small block dense with error keywords. The claim is the three
  classifications a sampleable block can carry — `:json_array`,
  `:json_object`, and `:text` for a wrapped array or a long plain block —
  and the allowlist's order decides between this family and another
  claimant (put the lossless `json_array` first: lossless-first is the
  shaping rule).
  """

  @behaviour Ixway.Shape.Family

  alias Ixway.Shape.Families.Extractive
  alias Ixway.Shape.{Marker, Wrapper}

  @min_bytes 1024
  @min_elements 9
  @budget 15
  @head_fraction 0.30
  @tail_fraction 0.15
  @rare_field 0.2
  @common_field 0.8
  @top_coverage 0.8
  @top_max 5
  @enum_range 2..50
  @sigma 2.0
  @error_keywords ~w(error exception failed failure critical fatal crash panic abort timeout denied rejected)
  @error_max_bytes 8_000
  @error_min_keywords 2
  @claims [:json_array, :json_object, :text]

  @impl true
  def family, do: :sampling

  @impl true
  def detects, do: @claims

  @impl true
  def lossy?, do: true

  # Measured cold cost per byte of block content, `applicable?/2` plus
  # `shape/2` with the classification uncached: two JSON decodes, the
  # per-field statistics, one re-encode — 190-330 ns/byte over 14KB-105KB
  # of records (2026-08-21). Declared at the top of that range; under
  # `json_array`'s 360, so that family's ceiling stays the tightest.
  @impl true
  def cost_per_byte_ns, do: 330

  @impl true
  def applicable?(text, :string) when is_binary(text), do: candidate?(text)

  def applicable?([%{"type" => "text", "text" => text}], :array) when is_binary(text),
    do: candidate?(text)

  def applicable?(_value, _kind), do: false

  @impl true
  def shape(text, :string) when is_binary(text), do: fold_text(text)

  def shape([%{"type" => "text", "text" => text} = block], :array) when is_binary(text) do
    with {:ok, folded, originals} <- fold_text(text),
         do: {:ok, [Map.put(block, "text", folded)], originals}
  end

  def shape(_value, _kind), do: :skip

  defp candidate?(text) do
    {_leading, target, _trailing} = Wrapper.split(text)

    byte_size(target) >= @min_bytes and not Marker.marked?(text) and
      Ixway.Shape.detection(text) in @claims and match?({:ok, _shape}, subject(target))
  end

  defp fold_text(text) do
    {leading, target, trailing} = Wrapper.split(text)

    with true <- candidate?(text),
         {:ok, folded} <- sample(target) do
      {:ok, leading <> folded <> trailing, [{Marker.id(target), target}]}
    else
      _declined -> :skip
    end
  end

  # What in the target is sampleable: a list, a list under one key of an
  # object (the largest), or the lines of a text block.
  defp subject(target) do
    case Jason.decode(target) do
      {:ok, list} when is_list(list) -> list_subject(list)
      {:ok, map} when is_map(map) -> object_subject(map)
      {:ok, _scalar} -> :error
      {:error, _not_json} -> text_subject(target)
    end
  end

  defp list_subject(list) when length(list) >= @min_elements, do: {:ok, {:list, list}}
  defp list_subject(_short), do: :error

  defp object_subject(map) do
    map
    |> Enum.filter(fn {_key, value} -> is_list(value) and length(value) >= @min_elements end)
    |> Enum.max_by(fn {_key, value} -> length(value) end, fn -> nil end)
    |> case do
      nil -> :error
      {key, list} -> {:ok, {:object, map, key, list}}
    end
  end

  # The tool-error protection is for text: a list's error records are what
  # the must-keep rule exists for, not a reason to decline it.
  defp text_subject(target) do
    lines = String.split(target, "\n")

    if length(lines) >= @min_elements and not tool_error?(target),
      do: {:ok, {:text, lines}},
      else: :error
  end

  @doc """
  The fold over a bare target: the sampled rendering, or `:skip` when the
  planner keeps everything or the result is not smaller. Pure in `target`.
  """
  @spec sample(target :: binary()) :: {:ok, binary()} | :skip
  def sample(target) when is_binary(target) do
    marker = Marker.id(target)

    with {:ok, shape} <- subject(target),
         {:ok, folded} <- render(shape, marker),
         true <- byte_size(folded) < byte_size(target) do
      {:ok, folded}
    else
      _declined -> :skip
    end
  end

  defp render({:list, list}, marker) do
    with {:ok, kept, elided} <- plan(list) do
      {:ok, Jason.encode!(kept ++ [sentinel(list, elided, marker)])}
    end
  end

  defp render({:object, map, key, list}, marker) do
    with {:ok, kept, elided} <- plan(list) do
      {:ok, Jason.encode!(Map.put(map, key, kept ++ [sentinel(list, elided, marker)]))}
    end
  end

  defp render({:text, lines}, marker) do
    with {:ok, indices} <- keep_indices(lines) do
      {:ok, Extractive.render(lines, indices, length(lines), marker)}
    end
  end

  # Kept elements in order and how many were dropped, or `:error` when the
  # plan keeps everything (nothing to sample).
  defp plan(list) do
    with {:ok, indices} <- keep_indices(list) do
      kept =
        list |> Enum.with_index() |> Enum.filter(fn {_e, i} -> MapSet.member?(indices, i) end)

      {:ok, Enum.map(kept, &elem(&1, 0)), length(list) - length(kept)}
    end
  end

  @doc false
  @spec keep_indices(elements :: [term()]) :: {:ok, MapSet.t(non_neg_integer())} | :error
  def keep_indices(elements) do
    n = length(elements)
    indexed = Enum.with_index(elements)
    unique = first_occurrences(indexed)
    must = must_keep(elements, unique)
    kept = MapSet.union(must, budgeted(unique))

    if MapSet.size(kept) >= n, do: :error, else: {:ok, kept}
  end

  # Indices of first occurrences, in order: exact duplicates are dropped
  # before the plan and counted as elided.
  defp first_occurrences(indexed) do
    indexed
    |> Enum.reduce({[], MapSet.new()}, fn {element, i}, {keep, seen} ->
      if MapSet.member?(seen, element),
        do: {keep, seen},
        else: {[i | keep], MapSet.put(seen, element)}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  # Head, tail and stride over the unique indices, to the budget.
  defp budgeted(unique) do
    n = length(unique)

    if n <= @budget do
      MapSet.new(unique)
    else
      head = ceil(@head_fraction * @budget)
      tail = ceil(@tail_fraction * @budget)
      middle_count = n - head - tail
      stride_count = @budget - head - tail

      positions =
        MapSet.new(0..(head - 1))
        |> MapSet.union(
          MapSet.new(0..(stride_count - 1), fn k ->
            head + div(k * middle_count, stride_count)
          end)
        )
        |> MapSet.union(MapSet.new((n - tail)..(n - 1)))

      {kept, _position} =
        Enum.reduce(unique, {MapSet.new(), 0}, fn index, {kept, position} ->
          keep_position(index, kept, position, positions)
        end)

      kept
    end
  end

  defp keep_position(index, kept, position, positions) do
    kept = if MapSet.member?(positions, position), do: MapSet.put(kept, index), else: kept
    {kept, position + 1}
  end

  # The never-drop set, over the unique elements.
  defp must_keep(elements, unique) do
    by_index = elements |> Enum.with_index() |> Map.new(fn {e, i} -> {i, e} end)
    items = Enum.map(unique, &Map.fetch!(by_index, &1))
    by_position = Map.new(Enum.with_index(unique), fn {index, pos} -> {pos, index} end)

    [errors(items), structural_outliers(items), numeric_anomalies(items), change_points(items)]
    |> Enum.concat()
    |> Enum.map(&Map.fetch!(by_position, &1))
    |> MapSet.new()
  end

  defp errors(items) do
    for {item, pos} <- Enum.with_index(items),
        lower = item |> text_of() |> String.downcase(),
        Enum.any?(@error_keywords, &String.contains?(lower, &1)),
        do: pos
  end

  defp text_of(item) when is_binary(item), do: item
  defp text_of(item), do: Jason.encode!(item)

  # Headroom's `detect_structural_outliers`: rare fields, then rare values
  # of common fields. Records only, five or more of them.
  defp structural_outliers(items) do
    records = for {item, pos} <- Enum.with_index(items), is_map(item), do: {item, pos}
    n = length(records)

    if n < 5 do
      []
    else
      counts = field_counts(records)
      rare = for {key, count} <- counts, count < n * @rare_field, do: key
      common = for {key, count} <- counts, count >= n * @common_field, do: key
      rare_field = for {item, pos} <- records, Enum.any?(rare, &Map.has_key?(item, &1)), do: pos
      rare_field ++ Enum.flat_map(Enum.sort(common), &rare_values(records, &1))
    end
  end

  defp field_counts(records) do
    Enum.reduce(records, %{}, fn {item, _pos}, acc ->
      Enum.reduce(Map.keys(item), acc, &Map.update(&2, &1, 1, fn c -> c + 1 end))
    end)
  end

  # For one common field: the values outside the top set that covers 80%
  # of the records, when the field reads as an enum (2..50 distinct values,
  # at most five in the top set).
  defp rare_values(records, key) do
    values = for {item, pos} <- records, Map.has_key?(item, key), do: {enum_key(item[key]), pos}
    distinct = values |> Enum.map(&elem(&1, 0)) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    with true <- length(distinct) in @enum_range,
         top when length(top) <= @top_max <- top_set(values) do
      for {value, pos} <- values, value not in top, do: pos
    else
      _not_an_enum -> []
    end
  end

  defp top_set(values) do
    total = length(values)

    values
    |> Enum.frequencies_by(&elem(&1, 0))
    |> Enum.sort_by(fn {value, count} -> {-count, value} end)
    |> Enum.reduce_while({[], 0}, fn {value, count}, {top, covered} ->
      if covered >= total * @top_coverage,
        do: {:halt, {top, covered}},
        else: {:cont, {[value | top], covered + count}}
    end)
    |> elem(0)
  end

  defp enum_key(nil), do: nil
  defp enum_key(value) when is_binary(value), do: value
  defp enum_key(value) when is_number(value) or is_boolean(value), do: to_string(value)
  defp enum_key(value), do: Jason.encode!(value)

  # A number beyond two standard deviations of its column: the elements
  # themselves when they are numbers, each numeric field when records.
  defp numeric_anomalies(items), do: Enum.flat_map(numeric_columns(items), &beyond_sigma/1)

  defp beyond_sigma(column) do
    {mean, sd} = column |> Enum.map(&elem(&1, 0)) |> stats()
    if sd > 0, do: for({v, pos} <- column, abs(v - mean) > @sigma * sd, do: pos), else: []
  end

  # Each column as `[{value, position}]`.
  defp numeric_columns(items) do
    case numeric_shape(items) do
      :numbers -> [Enum.with_index(items)]
      :records -> record_columns(items)
      :other -> []
    end
  end

  defp numeric_shape(items) do
    Enum.reduce_while(items, :numbers, fn
      item, _shape when is_map(item) -> {:halt, :records}
      item, :numbers when is_number(item) -> {:cont, :numbers}
      _item, _shape -> {:cont, :other}
    end)
  end

  defp record_columns(items) do
    items
    |> Enum.with_index()
    |> Enum.flat_map(&numeric_fields/1)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.values()
    |> Enum.filter(&(length(&1) >= 5))
  end

  defp numeric_fields({item, pos}) when is_map(item),
    do: for({k, v} <- item, is_number(v), do: {k, {v, pos}})

  defp numeric_fields(_not_a_record), do: []

  # Where a numeric series jumps by more than two standard deviations, keep
  # both sides of the jump.
  defp change_points([_, _, _, _, _ | _] = items) do
    if Enum.all?(items, &is_number/1), do: jumps(items), else: []
  end

  defp change_points(_short), do: []

  defp jumps(series) do
    {_mean, sd} = stats(series)

    series
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.with_index()
    |> Enum.flat_map(fn {[a, b], i} ->
      if sd > 0 and abs(b - a) > @sigma * sd, do: [i, i + 1], else: []
    end)
  end

  defp stats(values) do
    n = length(values)
    mean = Enum.sum(values) / n
    variance = Enum.reduce(values, 0.0, fn v, acc -> acc + (v - mean) * (v - mean) end) / n
    {mean, :math.sqrt(variance)}
  end

  defp sentinel(list, elided, marker) do
    notice = Marker.notice(length(list) - elided, length(list), "items", marker)

    if Enum.all?(list, &is_map/1),
      do: %{"_ixway_elided" => elided, "retrieve" => notice},
      else: notice
  end

  defp tool_error?(target) do
    byte_size(target) <= @error_max_bytes and
      target
      |> String.downcase()
      |> then(fn lower -> Enum.count(@error_keywords, &String.contains?(lower, &1)) end) >=
        @error_min_keywords
  end
end
