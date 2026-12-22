# Read passive Temper timing data without rerunning tests. Select one completed
# invocation explicitly when comparing a full suite with a focused probe.
# MIX_ENV=test mix run --no-start scripts/profile_test_history.exs PATH [--run-id ID]
{opts, paths, invalid} =
  OptionParser.parse(System.argv(), strict: [run_id: :string, limit: :integer])

limit = Keyword.get(opts, :limit, 20)

if invalid != [] or paths == [] or limit not in 1..100 do
  Mix.raise("Expected history files/directories, optional --run-id ID and --limit 1..100")
end

files =
  paths
  |> Enum.flat_map(fn path ->
    if File.dir?(path), do: Path.wildcard(Path.join(path, "**/history-*.jsonl")), else: [path]
  end)
  |> Enum.uniq()

records =
  Enum.flat_map(files, fn path ->
    path
    |> File.stream!()
    |> Stream.reject(&(String.trim(&1) == ""))
    |> Enum.map(&Jason.decode!/1)
  end)
  |> Enum.uniq()

completed = Enum.filter(records, &(&1["kind"] == "suite"))

suite =
  case opts[:run_id] do
    nil -> Enum.max_by(completed, &{&1["at"], &1["run_id"]}, fn -> nil end)
    id -> Enum.find(completed, &(&1["run_id"] == id))
  end

if is_nil(suite), do: Mix.raise("No matching completed invocation; no timing claim can be made")
tests = Enum.filter(records, &(&1["kind"] == "test" and &1["run_id"] == suite["run_id"]))
measured = Enum.filter(tests, &is_number(&1["time_us"]))

seconds = fn
  nil -> "unknown"
  us -> Float.round(us / 1_000_000, 3)
end

IO.puts("Invocation: #{suite["run_id"]}; recorded at #{suite["at"]}")
IO.puts("Outcomes: #{inspect(Enum.frequencies_by(tests, & &1["status"]))}")

IO.puts(
  "Context: #{inspect(Enum.uniq(Enum.map(tests, &Map.take(&1, ~w(sha dirty seed elixir otp partition)))))}"
)

IO.puts(
  "ExUnit execution: #{seconds.(suite["times_us"]["run"])}s; async: #{seconds.(suite["times_us"]["async"])}s"
)

IO.puts(
  "This invocation may be focused. Test sums omit loading/cleanup and overlap during async execution."
)

IO.puts("\nLargest module test-time sums (seconds, async, count, module):")

measured
|> Enum.group_by(&{&1["module"], &1["async"]})
|> Enum.map(fn {{module, async}, rows} ->
  {Enum.sum(Enum.map(rows, & &1["time_us"])), async, length(rows), module}
end)
|> Enum.sort_by(&elem(&1, 0), :desc)
|> Enum.take(limit)
|> Enum.each(fn {us, async, count, module} ->
  IO.puts("#{seconds.(us)}\t#{async}\t#{count}\t#{module}")
end)

IO.puts("\nSlowest measured tests (seconds, file:line, name):")

measured
|> Enum.sort_by(& &1["time_us"], :desc)
|> Enum.take(limit)
|> Enum.each(fn row ->
  IO.puts("#{seconds.(row["time_us"])}\t#{row["file"]}:#{row["line"]}\t#{row["name"]}")
end)
