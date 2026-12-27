defmodule Ixway.CapabilityFixtures do
  @moduledoc """
  The committed slice of Epoch AI's published zip, and the helpers that make it
  look like one.

  `test/support/fixtures/capabilities/epoch/` holds two kinds of file.

    * `benchmark_metadata.csv`, `gpqa_diamond.csv` and
      `swe_bench_verified.csv` are rows cut verbatim — headers, values,
      quoting and all — from `benchmark_data.zip` retrieved 2026-09-05 from
      <https://epoch.ai/data/benchmark_data.zip>. They are Epoch AI's own
      data, licensed CC BY 4.0, reproduced here under that licence and
      credited as:

      > Epoch AI, 'AI Benchmarking Hub'. Published online at epoch.ai.
      > Retrieved from 'https://epoch.ai/benchmarks' [online resource].

    * The `*_external.csv` files are synthetic. Epoch republishes those
      benchmarks from other publishers, whose data keeps its own terms, so
      the fixture keeps the real files' headers, model labels and layout
      while every score, agent, source and note is invented.

  Together they carry, deliberately:

    * `claude-opus-5` (a label that resolves exactly, no variant),
      `claude-sonnet-5_max` (an effort suffix), `claude-fable-5-1_medium` (an
      effort suffix on a hyphen-heavy id) and `claude-haiku-4-5-20251001` (a
      date suffix, which only `proposed_fuzzy` reaches);
    * a **multi-line quoted field** in `live_bench_external.csv`'s
      `Training compute notes`, which is the case a line-oriented reader
      silently truncates on;
    * two Terminal-Bench rows for one model on one date under two different
      agents, which collide on the ADR's grain because `harness` is not part
      of it;
    * only six of the fifteen declared benchmark files, so the ingest's
      `missing_file` drop path runs on every fixture run rather than only
      when a publisher removes something.

  `zip/1` builds a real zip in memory, so the adapter uses the same archive
  reader for fixtures and the published file.
  """

  @dir "test/support/fixtures/capabilities/epoch"

  @doc "Every fixture file as `%{basename => content}`."
  @spec files() :: %{String.t() => binary()}
  def files do
    @dir
    |> File.ls!()
    |> Map.new(fn name -> {name, File.read!(Path.join(@dir, name))} end)
  end

  @doc "One fixture file's content."
  @spec file(name :: String.t()) :: binary()
  def file(name), do: File.read!(Path.join(@dir, name))

  @doc """
  A real zip archive, in memory, from a `%{name => content}` map.

  Defaults to the committed fixture. Pass a doctored map to exercise a
  publisher renaming a column: `zip(Map.put(files(), "gpqa_diamond.csv",
  renamed))`.
  """
  @spec zip(files :: %{String.t() => binary()} | nil) :: binary()
  def zip(files \\ nil) do
    entries =
      (files || files())
      |> Enum.map(fn {name, content} -> {String.to_charlist(name), content} end)

    {:ok, {_name, archive}} = :zip.create(~c"epoch.zip", entries, [:memory])
    archive
  end

  @doc "`zip/1` with every entry stamped `date`, as if the archive were built then."
  @spec zip_built(date :: :calendar.datetime(), files :: %{String.t() => binary()} | nil) ::
          binary()
  def zip_built(date, files \\ nil) do
    entries =
      Enum.map(files || files(), fn {name, content} ->
        info =
          {:file_info, byte_size(content), :regular, :read_write, date, date, date, 0o100644, 1,
           0, 0, 0, 0, 0}

        {String.to_charlist(name), content, info}
      end)

    {:ok, {_name, archive}} = :zip.create(~c"epoch.zip", entries, [:memory])
    archive
  end

  @doc """
  Writes `zip/1` to a temporary path and hands it to `fun`, cleaning up after.

  The adapter takes a path, not bytes, because that is what an operator has
  after downloading the archive.
  """
  @spec with_zip(files :: %{String.t() => binary()} | nil, (String.t() -> result)) :: result
        when result: term()
  def with_zip(files \\ nil, fun) do
    path = Path.join(System.tmp_dir!(), "ixway-epoch-#{System.unique_integer([:positive])}.zip")
    File.write!(path, zip(files))

    try do
      fun.(path)
    after
      File.rm(path)
    end
  end

  @doc """
  A SWE-bench Verified run archive laid out the way the adapter reads one.

  `runs` are `{run_dir, model_label, agent, resolved_instance_ids}` tuples.
  The difficulty map is small and explicit rather than the real 500 rows: what
  the adapter has to get right is the band arithmetic and the `deep` band's
  honesty, and three instances in a band is exactly the shape the real data
  has.
  """
  @spec swebench_dir(difficulty :: %{String.t() => String.t()}, runs :: [tuple()]) :: String.t()
  def swebench_dir(difficulty, runs) do
    dir = Path.join(System.tmp_dir!(), "ixway-swebench-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "difficulty.json"), Jason.encode!(difficulty))

    Enum.each(runs, fn {run_dir, model, agent, resolved} ->
      base = Path.join([dir, "runs", run_dir])
      File.mkdir_p!(Path.join(base, "results"))

      File.write!(
        Path.join([base, "results", "results.json"]),
        Jason.encode!(%{"resolved" => resolved, "no_generation" => [], "generated" => []})
      )

      File.write!(Path.join(base, "metadata.yaml"), metadata_yaml(model, agent))
    end)

    dir
  end

  # The shape the SWE-bench/experiments submission template produces.
  defp metadata_yaml(model, agent) do
    """
    name: #{agent} (#{model})
    oss: true
    site: https://github.com/SWE-bench/experiments
    verified: true
    tags:
      model:
        - #{model}
      agent: #{agent}
      os_model: false
    info:
      mini-swe-agent_version: 1.14.0
    """
  end
end
