defmodule Ixway.LocalBench.JourneySamples do
  def database_facts(path) do
    %{rows: [values]} =
      Ixway.Repo.query!(
        "SELECT current_setting('server_version_num'), current_setting('synchronous_commit'), current_setting('jit'), current_setting('shared_buffers'), current_setting('work_mem'), current_setting('fsync'), current_setting('full_page_writes')"
      )

    facts =
      Enum.zip(
        ~w(version synchronous_commit jit shared_buffers work_mem fsync full_page_writes),
        values
      )
      |> Map.new()

    File.write!(
      path <> ".db.json",
      Jason.encode!(
        Map.merge(facts, %{
          "pool_size" => Ixway.Repo.config()[:pool_size],
          "pool" => inspect(Ixway.Repo.config()[:pool])
        })
      )
    )
  end

  def timed(fun) do
    start = System.monotonic_time(:nanosecond)
    result = fun.()
    {System.monotonic_time(:nanosecond) - start, result}
  end

  def record(path, label, samples, fixture) do
    record_many(path, [{label, samples}], fixture)
  end

  def record_many(path, series, fixture) do
    rows = if File.exists?(path), do: Jason.decode!(File.read!(path)), else: %{}

    rows =
      Enum.reduce(series, rows, fn {label, samples}, acc ->
        previous = get_in(acc, [label, "samples_ns"]) || []
        Map.put(acc, label, %{"fixture" => fixture, "samples_ns" => previous ++ samples})
      end)

    File.write!(path <> ".partial", Jason.encode!(rows))
    File.rename!(path <> ".partial", path)
  end
end
