defmodule Ixway.Capabilities.Source.EpochAI do
  @moduledoc """
  Ingests Epoch AI's published benchmark zip (ADR-0084 decision 5, seed 1).

  Epoch's AI Benchmarking Hub publishes one CSV per benchmark, each keyed by a
  `Model version` label, plus a `benchmark_metadata.csv` naming every file's
  score column. It is CC-BY, which is the least burdensome licence among
  the sources reviewed and is still an attribution obligation at the point
  of display — so the source ships `enabled: false` like every other, and
  every surface that renders a score renders `attribution_text` beside it.

  ## `benchmarks/0` is the mapping, and it is the authority

  The `(file, column) -> task_class` table below is data in this module. It is
  what makes Epoch's `Aider polyglot` a `code_synthesis` measurement, and
  changing that judgement means changing this list rather than a query
  somewhere downstream. Two things about it are worth knowing:

    * **Every entry is verified against the zip's own headers before it is
      trusted** — not against `benchmark_metadata.csv`, which is where the
      declared columns were *read from* but which does not cover every file
      it ships beside (LiveBench has no metadata row and four usable columns).
      An entry whose file is missing, or whose column has been renamed, is
      dropped and named in the ingest summary. A publisher who renames
      `Accuracy mean` should cost this source one benchmark, not the whole
      run.
    * **One file can carry several classes.** `live_bench_external.csv`
      publishes `Coding average`, `Reasoning average`, `Language average` and
      `IF Average` side by side, and each is its own benchmark row.

  ## Every Epoch row is `unstratified`

  Epoch publishes an aggregate per benchmark. It labelled no item by
  difficulty, so it measured no complexity level, and filing its number under
  `routine` because most items probably are would invent the axis this table
  exists for (ADR-0084 decision 1). Only the per-instance SWE-bench seed
  produces a real level.

  ## Provenance follows the filename

  Epoch marks externally-sourced files with an `_external` suffix. Those are
  `vendor_reported`; the files Epoch ran itself (`swe_bench_verified.csv`,
  `gpqa_diamond.csv`, `math_level_5.csv`, `otis_mock_aime_2024_2025.csv`) are
  `measured_external` and are weighted no differently here — the distinction
  is recorded on the row and read by anyone who cares, rather than baked into
  a number.

  The licence follows the filename the same way. Epoch's CC BY covers the
  benchmarks it ran; it republishes `_external` files from other publishers,
  whose data keeps its own terms, and those rows record that instead.

  ## The labels are `model id + effort suffix`

  `claude-sonnet-5_max`, `claude-fable-5-1_high`, `claude-opus-4-6_32K`. One
  model commonly appears under several, and each is one more measurement of
  the same model — which is why `variant` joins the unique grain and the
  projection averages across variants exactly as it averages across sources.
  `Ixway.Capabilities.Aliases` does the split against `effort_suffixes/0`
  below; a suffix that is part of a model's *name* (`_8B`, `_7b`, `_mistral`)
  is deliberately absent from that list, so those labels keep their whole
  spelling and resolve or do not on their own merits.

  ## An unchanged score adds no row

  Most of these files give no version, and many give no date for a score. The
  archive can't supply either: every entry in it carries the time it was built,
  so a new build dates all of them anew, changed or not. So a score without a
  version is stored under the fixed version `"unversioned"`, which keeps a
  benchmark's models in one cohort, and each row is compared with the live one
  it would replace:

    * the same score, without a newer date of its own, is not written again;
    * a newer date of its own supersedes the live row;
    * a changed score without a newer date takes the archive's date, and is left
      out if that is no newer than the live row either.

  An archive older than the last one seeded can therefore still bring back an
  earlier score: a live row dated by its own measurement doesn't say which
  archive it came from.
  """

  import Ecto.Query, only: [from: 2]

  alias Ixway.{BoundedFile, Capabilities}
  alias Ixway.Capabilities.{Aliases, CSV, Score}
  alias Ixway.Repo

  @name "epoch_ai"

  @url "https://epoch.ai/data/benchmark_data.zip"
  @max_archive_bytes 8 * 1024 * 1024
  @max_entry_bytes 1024 * 1024
  @max_directory_entries 512

  require Record
  Record.defrecordp(:zip_file, Record.extract(:zip_file, from_lib: "stdlib/include/zip.hrl"))
  Record.defrecordp(:file_info, Record.extract(:file_info, from_lib: "kernel/include/file.hrl"))

  # Epoch's documented reasoning-effort suffixes, plus a thinking budget
  # written as digits with an optional `K`. Nothing here is a guess: each was
  # read off the published `Model version` column, and the list is short on
  # purpose — an over-eager suffix set strips real name parts and produces the
  # near-miss ADR-0084 decision 3 refuses.
  @effort_suffixes ~w(minimal low medium high xhigh max none unknown thinking)

  @digit_suffix ~r/\A\d+[Kk]?\z/

  @doc "This source's `capability_sources` descriptor."
  @spec descriptor() :: map()
  def descriptor do
    %{
      name: @name,
      display_name: "Epoch AI Benchmarking Hub",
      trust_weight: 1.0,
      default_provenance: "measured_external",
      license: "CC-BY-4.0",
      terms_url: "https://creativecommons.org/licenses/by/4.0/",
      attribution_text:
        "Epoch AI, 'AI Benchmarking Hub'. Published online at epoch.ai. " <>
          "Retrieved from 'https://epoch.ai/benchmarks' [online resource]. " <>
          "Licensed CC BY 4.0. Benchmarks Epoch republishes from external " <>
          "projects keep their publishers' terms.",
      refresh_interval_s: 86_400
    }
  end

  @doc "The source's name, as every score row spells it."
  @spec name() :: String.t()
  def name, do: @name

  @doc """
  The documented effort suffixes, for `Ixway.Capabilities.Aliases.resolve/3`.
  """
  @spec effort_suffixes() :: [String.t()]
  def effort_suffixes, do: @effort_suffixes

  @doc """
  The declared `(file, column) -> task_class` mapping.

  Data, not configuration: an operator who disagrees with a judgement here
  disagrees with this module, which is where the argument belongs.
  """
  @spec benchmarks() :: [map()]
  def benchmarks do
    [
      # code_repair
      b("swe_bench_verified", "swe_bench_verified.csv", "Best score (across scorers)",
        class: "code_repair",
        unit: "pass_rate"
      ),
      b("deepswe", "deepswe_external.csv", "Pass@1",
        class: "code_repair",
        unit: "pass_rate"
      ),

      # code_synthesis
      b("aider_polyglot", "aider_polyglot_external.csv", "Percent correct",
        class: "code_synthesis",
        unit: "pass_rate"
      ),
      b("frontiercode", "frontiercode_external.csv", "Main score",
        class: "code_synthesis",
        unit: "index_0_1"
      ),

      # agentic_tool_use
      b("terminal_bench", "terminalbench_external.csv", "Accuracy mean",
        class: "agentic_tool_use",
        unit: "accuracy",
        harness_column: "Agent"
      ),
      b("metr_time_horizons", "metr_time_horizons_external.csv", "Time horizon",
        class: "agentic_tool_use",
        unit: "minutes_horizon_50",
        version_column: "METR version",
        caveat:
          "A 50% success time horizon is a ruler for task difficulty, not a claim " <>
            "about how long this model takes. It must never leak into latency prediction."
      ),
      b("osworld_2", "osworld_2_external.csv", "Binary accuracy",
        class: "agentic_tool_use",
        unit: "accuracy"
      ),

      # reasoning_analysis
      b("gpqa_diamond", "gpqa_diamond.csv", "Best score (across scorers)",
        class: "reasoning_analysis",
        unit: "accuracy"
      ),
      b("math_level_5", "math_level_5.csv", "Best score (across scorers)",
        class: "reasoning_analysis",
        unit: "accuracy"
      ),
      b("otis_mock_aime_2024_2025", "otis_mock_aime_2024_2025.csv", "Best score (across scorers)",
        class: "reasoning_analysis",
        unit: "accuracy"
      ),
      b("hle", "hle_external.csv", "Accuracy", class: "reasoning_analysis", unit: "accuracy"),

      # prose_docs
      b("lech_mazur_writing", "lech_mazur_writing_external.csv", "Mean score",
        class: "prose_docs",
        unit: "index_0_10"
      ),
      b("fiction_livebench", "fictionlivebench_external.csv", "16k token score",
        class: "prose_docs",
        unit: "accuracy"
      ),

      # LiveBench — one file, four classes.
      b("livebench_coding", "live_bench_external.csv", "Coding average",
        class: "code_synthesis",
        unit: "index_0_100",
        version_column: "LiveBench Version"
      ),
      b("livebench_reasoning", "live_bench_external.csv", "Reasoning average",
        class: "reasoning_analysis",
        unit: "index_0_100",
        version_column: "LiveBench Version"
      ),
      b("livebench_language", "live_bench_external.csv", "Language average",
        class: "prose_docs",
        unit: "index_0_100",
        version_column: "LiveBench Version"
      ),
      b("livebench_instruction_following", "live_bench_external.csv", "IF Average",
        class: "instruction_following",
        unit: "index_0_100",
        version_column: "LiveBench Version"
      )
    ]
  end

  defp b(id, file, column, opts) do
    %{
      benchmark_id: id,
      file: file,
      column: column,
      task_class: Keyword.fetch!(opts, :class),
      score_unit: Keyword.fetch!(opts, :unit),
      harness_column: Keyword.get(opts, :harness_column),
      version_column: Keyword.get(opts, :version_column),
      caveat: Keyword.get(opts, :caveat)
    }
  end

  # Whichever of these a file happens to carry is when the *measurement* was
  # made. `Release date` is deliberately absent: it dates the model, not the
  # run, and using it would make every benchmark look as old as its subject.
  @observed_columns ["Started at", "Date of evaluation", "Run date", "Created"]

  # The version of a score whose file or row gives none.
  @unversioned "unversioned"

  @source_columns ["Source link", "Source Link", "Log viewer", "Source"]

  @default_source_url "https://epoch.ai/benchmarks"

  @doc """
  Reads the zip and writes score and alias rows.

  Options:

    * `:file` — a path to a downloaded `benchmark_data.zip`.
    * `:fetch` — `true` to pull `#{@url}` with `Req`.
    * `:zip_date` — the archive's date, for a new or changed score that has no
      newer date of its own. Defaults to the newest entry in the archive, or to
      the current time when no entry has a usable date.

  The archive is limited to 8 MiB and 512 entries. Only the declared benchmark
  CSVs are expanded, with at most 1 MiB per CSV and one entry per basename.

  Returns a summary map the seed task prints: rows inserted and superseded,
  labels resolved and not, the benchmarks that were dropped and why.
  """
  @spec ingest(opts :: keyword()) :: {:ok, map()} | {:error, term()}
  def ingest(opts \\ []) do
    with {:ok, files, built_at} <- read_zip(opts) do
      {:ok, run(files, archive_date(opts[:zip_date], built_at))}
    end
  end

  defp read_zip(opts) do
    cond do
      path = opts[:file] -> unzip(BoundedFile.read(path, @max_archive_bytes))
      opts[:fetch] -> unzip(fetch())
      true -> {:error, :no_source_given}
    end
  end

  defp fetch do
    case Req.get(@url, receive_timeout: 120_000, raw: true, into: &collect_archive/2) do
      {:ok, %Req.Response{private: %{epoch_archive_overflow: true}}} -> {:error, :too_large}
      {:ok, %Req.Response{status: 200, body: body}} -> {:ok, IO.iodata_to_binary(body || [])}
      {:ok, %Req.Response{status: status}} -> {:error, {:http_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp collect_archive({:data, bytes}, {request, response}) do
    size = Map.get(response.private, :epoch_archive_bytes, 0) + byte_size(bytes)

    if size > @max_archive_bytes do
      {:halt, {request, Req.Response.put_private(response, :epoch_archive_overflow, true)}}
    else
      response = Req.Response.put_private(response, :epoch_archive_bytes, size)
      {:cont, {request, %{response | body: [response.body || [], bytes]}}}
    end
  end

  defp unzip({:ok, binary}) do
    result =
      with {:ok, archive} <- :zip.zip_open(binary, [:memory]) do
        try do
          read_directory(archive, binary)
        after
          :zip.zip_close(archive)
        end
      end

    case result do
      {:ok, files, built_at} -> {:ok, files, built_at}
      {:error, reason} -> {:error, {:bad_zip, reason}}
    end
  end

  defp unzip({:error, reason}), do: {:error, reason}

  defp read_directory(archive, binary) do
    case :zip.zip_list_dir(archive) do
      {:ok, [_comment | entries]} when length(entries) <= @max_directory_entries ->
        with {:ok, files} <- read_entries(entries, archive, binary),
             do: {:ok, files, built_at(entries)}

      {:ok, _entries} ->
        {:error, :too_many_entries}

      {:error, _reason} = error ->
        error
    end
  end

  defp archive_date(%Date{} = date, _built_at), do: midnight(date)
  defp archive_date(nil, built_at), do: built_at

  # Zip stamps have no time zone, so one can lie ahead of now, where it would
  # outrank tomorrow's archive. 1980 is where the format starts, and what a tool
  # writes when it has no date to give.
  defp built_at(entries) do
    now = DateTime.utc_now()

    entries
    |> Enum.flat_map(&entry_date/1)
    |> Enum.max(DateTime, fn -> now end)
    |> then(&Enum.min([&1, now], DateTime))
  end

  defp entry_date(entry) do
    with {{year, _month, _day}, _time} = stamp when year > 1980 <-
           entry |> zip_file(:info) |> file_info(:mtime),
         {:ok, stamp} <- NaiveDateTime.from_erl(stamp, {0, 6}) do
      [DateTime.from_naive!(stamp, "Etc/UTC")]
    else
      _unusable -> []
    end
  end

  defp read_entries(entries, archive, binary) do
    wanted = MapSet.new(benchmarks(), & &1.file)

    Enum.reduce_while(entries, {:ok, %{}}, fn entry, {:ok, files} ->
      name = Path.basename(zip_file(entry, :name))

      case read_entry(archive, binary, entry, name, wanted, files) do
        {:ok, files} -> {:cont, {:ok, files}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp read_entry(archive, binary, entry, name, wanted, files) do
    if MapSet.member?(wanted, name) do
      with false <- Map.has_key?(files, name),
           {:ok, method, data} <- entry_data(binary, entry),
           {:ok, content} <- expand(method, data),
           {:ok, checksum} <- :zip.zip_get_crc32(zip_file(entry, :name), archive),
           true <- :erlang.crc32(content) == checksum do
        {:ok, Map.put(files, name, content)}
      else
        true -> {:error, {:duplicate_entry, name}}
        false -> {:error, {:bad_crc, name}}
        {:error, reason} -> {:error, {reason, name}}
      end
    else
      {:ok, files}
    end
  end

  # The central directory supplies offsets, lengths and CRCs. The length of
  # the expanded data is enforced on the bytes zlib returns on every step.
  defp entry_data(binary, zip_file(offset: offset, comp_size: size)) do
    case binary do
      <<_::binary-size(^offset), 0x04034B50::little-32, _version::16, flags::little-16,
        method::little-16, _metadata::128, name_size::little-16, extra_size::little-16,
        _name::binary-size(name_size), _extra::binary-size(extra_size), data::binary-size(^size),
        _rest::binary>>
      when Bitwise.band(flags, 1) == 0 ->
        {:ok, method, data}

      _ ->
        {:error, :bad_local_header}
    end
  end

  defp expand(0, data) when byte_size(data) <= @max_entry_bytes, do: {:ok, data}
  defp expand(0, _data), do: {:error, :entry_too_large}

  defp expand(8, data) do
    inflater = :zlib.open()

    try do
      :ok = :zlib.inflateInit(inflater, -15, :error)
      inflate(inflater, data, @max_entry_bytes, [])
    catch
      :error, :data_error -> {:error, :invalid_deflate}
    after
      :zlib.close(inflater)
    end
  end

  defp expand(_method, _data), do: {:error, :unsupported_compression}

  defp inflate(inflater, data, remaining, chunks) do
    case :zlib.safeInflate(inflater, data) do
      {status, output} ->
        remaining = remaining - IO.iodata_length(output)

        cond do
          remaining < 0 ->
            {:error, :entry_too_large}

          status == :continue ->
            inflate(inflater, <<>>, remaining, [chunks, output])

          status == :finished ->
            :ok = :zlib.inflateEnd(inflater)
            {:ok, IO.iodata_to_binary([chunks, output])}
        end

      {:need_dictionary, _adler, _output} ->
        {:error, :invalid_deflate}
    end
  end

  defp run(files, archive_date) do
    known = Aliases.known_ids()
    {applicable, dropped} = applicable(files)

    labels = collect_labels(files, applicable)
    resolutions = resolve_labels(labels, known)

    rows =
      applicable
      |> Enum.flat_map(&score_rows(&1, files, resolutions))
      |> fold_grain(archive_date)
      |> changed(archive_date)

    {inserted, superseded} = write(rows)
    Capabilities.record_sync(@name, "ok")

    %{
      source: @name,
      benchmarks: Enum.map(applicable, & &1.benchmark_id),
      dropped: dropped,
      inserted: inserted,
      superseded: superseded,
      labels: map_size(resolutions),
      resolved: Enum.count(resolutions, fn {_label, r} -> r.match_method == "exact" end),
      proposed:
        Enum.count(resolutions, fn {_label, r} ->
          r.match_method == "proposed_fuzzy" and r.model_ref != nil
        end),
      unresolved: Enum.count(resolutions, fn {_label, r} -> is_nil(r.model_ref) end),
      unresolved_labels:
        resolutions
        |> Enum.filter(fn {_label, r} -> is_nil(r.model_ref) end)
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort()
    }
  end

  # Verification, not trust: a declared benchmark whose file is gone or whose
  # column has been renamed is dropped with a reason, and the run continues.
  defp applicable(files) do
    {keep, dropped} =
      Enum.reduce(benchmarks(), {[], []}, fn benchmark, {keep, dropped} ->
        case verify(benchmark, files) do
          :ok -> {[benchmark | keep], dropped}
          {:drop, reason} -> {keep, [drop(benchmark, reason) | dropped]}
        end
      end)

    {Enum.reverse(keep), Enum.reverse(dropped)}
  end

  defp verify(benchmark, files) do
    case Map.fetch(files, benchmark.file) do
      :error -> {:drop, :missing_file}
      {:ok, content} -> column_present(benchmark, content)
    end
  end

  defp column_present(benchmark, content) do
    {headers, _rows} = CSV.parse(content)

    if benchmark.column in headers, do: :ok, else: {:drop, :missing_column}
  end

  defp drop(benchmark, reason), do: %{benchmark_id: benchmark.benchmark_id, reason: reason}

  defp collect_labels(files, applicable) do
    applicable
    |> Enum.map(& &1.file)
    |> Enum.uniq()
    |> Enum.flat_map(fn file ->
      files |> Map.fetch!(file) |> CSV.parse_maps() |> Enum.map(&Map.get(&1, "Model version", ""))
    end)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.uniq()
  end

  # An operator's own mapping wins over anything derived here, and is what
  # `mix ixway.capabilities.alias` writes. Every label — resolved or not —
  # gets its alias row, because the unresolved list is the operator's worklist.
  defp resolve_labels(labels, known) do
    operator = Aliases.operator_mapped(@name)
    suffixes = @effort_suffixes

    Map.new(labels, fn label ->
      {label, resolution(label, operator, known, suffixes)}
    end)
  end

  defp resolution(label, operator, known, suffixes) do
    case Map.fetch(operator, label) do
      {:ok, model_ref} ->
        {_base, variant} = Aliases.split_variant(label, suffixes ++ digit_suffixes(label))

        %{
          model_ref: model_ref,
          match_method: "operator_mapped",
          confidence: 1.0,
          variant: variant
        }

      :error ->
        resolved = Aliases.resolve(label, known, suffixes ++ digit_suffixes(label))
        {:ok, _row} = Aliases.upsert(@name, label, resolved)
        resolved
    end
  end

  # A thinking budget is written as digits (`_32K`, `_1K`, `_59K`), so the
  # suffix set is partly a function of the label. Matching a regex against the
  # label's own trailing segment keeps `Aliases.split_variant/2` a plain
  # string operation and keeps the digit rule stated here, beside the other
  # suffixes, rather than hidden in a shared helper.
  defp digit_suffixes(label) do
    case String.split(label, "_") do
      [_no_suffix] -> []
      parts -> digit_suffix(List.last(parts))
    end
  end

  defp digit_suffix(candidate) do
    if Regex.match?(@digit_suffix, candidate), do: [candidate], else: []
  end

  defp score_rows(benchmark, files, resolutions) do
    files
    |> Map.fetch!(benchmark.file)
    |> CSV.parse_maps()
    |> Enum.flat_map(&row(&1, benchmark, resolutions))
  end

  defp row(csv_row, benchmark, resolutions) do
    label = Map.get(csv_row, "Model version", "")
    resolution = Map.get(resolutions, label)

    with true <- routable?(resolution),
         {:ok, score_raw} <- number(Map.get(csv_row, benchmark.column)) do
      now = DateTime.utc_now()

      [
        %{
          id: Ecto.UUID.generate(),
          model_ref: resolution.model_ref,
          backend_id: nil,
          task_class: benchmark.task_class,
          complexity_level: "unstratified",
          score_raw: score_raw,
          score_unit: benchmark.score_unit,
          score_pct: nil,
          cohort_n: nil,
          sample_n: nil,
          ci_low: nil,
          ci_high: nil,
          source: @name,
          provenance: provenance(benchmark.file),
          benchmark_id: benchmark.benchmark_id,
          benchmark_version: version(csv_row, benchmark),
          variant: resolution.variant,
          harness: harness(csv_row, benchmark),
          scaffold_notes: nil,
          source_url: source_url(csv_row),
          license: license(benchmark.file),
          observed_at: observed_at(csv_row),
          ingested_at: now,
          superseded_at: nil,
          confidence: "medium",
          contaminated: false,
          caveat: benchmark.caveat,
          inserted_at: now,
          updated_at: now
        }
      ]
    else
      _unresolved_or_blank -> []
    end
  end

  # `proposed_fuzzy` carries a `model_ref` and is still not consumed — that is
  # the whole point of the method (ADR-0084 decision 3).
  defp routable?(nil), do: false

  defp routable?(%{model_ref: nil}), do: false

  defp routable?(%{match_method: method}), do: method in Aliases.routing_methods()

  # Epoch marks a file it did not run itself with an `_external` suffix.
  defp provenance(file) do
    if String.ends_with?(file, "_external.csv"), do: "vendor_reported", else: "measured_external"
  end

  # Epoch's CC BY covers the benchmarks it ran. It republishes the
  # `_external` files from other publishers, whose data keeps its own terms.
  defp license(file) do
    if String.ends_with?(file, "_external.csv"),
      do: "Publisher's terms (republished by Epoch AI)",
      else: "CC-BY-4.0"
  end

  defp version(_csv_row, %{version_column: nil}), do: @unversioned

  defp version(csv_row, %{version_column: column}),
    do: blank_to_nil(Map.get(csv_row, column)) || @unversioned

  defp harness(_csv_row, %{harness_column: nil}), do: nil

  defp harness(csv_row, %{harness_column: column}), do: blank_to_nil(Map.get(csv_row, column))

  defp source_url(csv_row) do
    Enum.find_value(@source_columns, @default_source_url, fn column ->
      value = blank_to_nil(Map.get(csv_row, column))
      if value && String.starts_with?(value, "http"), do: value
    end)
  end

  # Nil when the row has no date; `change/3` then decides which one it gets.
  defp observed_at(csv_row) do
    Enum.find_value(@observed_columns, fn column ->
      csv_row |> Map.get(column) |> blank_to_nil() |> parse_stamp()
    end)
  end

  defp parse_stamp(nil), do: nil

  defp parse_stamp(value) do
    case DateTime.from_iso8601(value) do
      {:ok, stamp, _offset} ->
        usec(stamp)

      _not_a_datetime ->
        case Date.from_iso8601(value) do
          {:ok, date} -> midnight(date)
          _not_a_date -> nil
        end
    end
  end

  # Epoch writes milliseconds (`…T22:21:07.000Z`), and the column is
  # `:utc_datetime_usec` — which refuses anything but six digits rather than
  # padding, so every stamp is widened here. The instant is unchanged: the
  # tuple's value is already in microseconds and only its declared precision
  # moves.
  defp usec(%DateTime{microsecond: {value, _precision}} = stamp),
    do: %{stamp | microsecond: {value, 6}}

  defp midnight(date), do: DateTime.new!(date, ~T[00:00:00.000000], "Etc/UTC")

  defp number(nil), do: :error

  defp number(value) do
    case value |> to_string() |> String.trim() |> Float.parse() do
      {number, _rest} -> {:ok, number}
      :error -> :error
    end
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  # Terminal-Bench publishes the same model under several agents and dates, and
  # `harness` is not part of the ADR's grain. Only the newest date counts, as a
  # later observation supersedes an earlier one. On one date, fold to the best
  # score, which is Epoch's own convention on the files it scores itself ("Best
  # score (across scorers)").
  defp fold_grain(rows, archive_date) do
    rows
    |> Enum.group_by(&grain/1)
    |> Enum.map(fn {_grain, group} ->
      Enum.max_by(group, fn row ->
        {DateTime.to_unix(row.observed_at || archive_date, :microsecond), row.score_raw}
      end)
    end)
  end

  # Everything that identifies a row except when it was observed.
  defp grain(row) do
    {row.model_ref, row.task_class, row.complexity_level, row.benchmark_id, row.benchmark_version,
     row.variant}
  end

  # The rows that say something the live ones don't, each with its date.
  defp changed(rows, archive_date) do
    live = live_rows()
    Enum.flat_map(rows, &change(&1, live[grain(&1)], archive_date))
  end

  defp change(row, nil, archive_date),
    do: [%{row | observed_at: row.observed_at || archive_date}]

  defp change(row, live, archive_date) do
    cond do
      newer?(row.observed_at, live) -> [row]
      row.score_raw == live.score_raw -> []
      newer?(archive_date, live) -> [%{row | observed_at: archive_date}]
      true -> []
    end
  end

  defp newer?(nil, _live), do: false
  defp newer?(date, live), do: DateTime.after?(date, live.observed_at)

  defp live_rows do
    Repo.all(
      from s in Score,
        where: s.source == @name and is_nil(s.superseded_at),
        order_by: s.observed_at,
        select:
          map(s, [
            :model_ref,
            :task_class,
            :complexity_level,
            :benchmark_id,
            :benchmark_version,
            :variant,
            :observed_at,
            :score_raw
          ])
    )
    |> Map.new(&{grain(&1), &1})
  end

  defp write([]), do: {0, 0}

  defp write(rows) do
    superseded = supersede(rows)

    inserted =
      rows
      |> Enum.chunk_every(500)
      |> Enum.reduce(0, fn chunk, total ->
        {count, _} =
          Repo.insert_all(Score, chunk,
            conflict_target: [
              :model_ref,
              :task_class,
              :complexity_level,
              :source,
              :benchmark_id,
              :benchmark_version,
              :variant,
              :observed_at
            ],
            on_conflict: :nothing
          )

        total + count
      end)

    {inserted, superseded}
  end

  # An existing live row for the same grain-minus-`observed_at`, older than
  # what just arrived, is superseded rather than deleted: the table has to be
  # able to answer what was believed when a request was routed.
  defp supersede(rows) do
    now = DateTime.utc_now()

    Enum.reduce(rows, 0, fn row, total ->
      {count, _} =
        Repo.update_all(
          supersede_query(row),
          set: [superseded_at: now, updated_at: now]
        )

      total + count
    end)
  end

  defp supersede_query(row) do
    from s in Score,
      where:
        is_nil(s.superseded_at) and s.source == ^row.source and
          s.model_ref == ^row.model_ref and s.task_class == ^row.task_class and
          s.complexity_level == ^row.complexity_level and
          s.benchmark_id == ^row.benchmark_id and
          s.benchmark_version == ^row.benchmark_version and s.variant == ^row.variant and
          s.observed_at < ^row.observed_at
  end
end
