defmodule Mix.Tasks.Ixway.CaptureCompact do
  @shortdoc "Preview or compact retained capture storage in bounded batches"
  @moduledoc """
  Preserves every stored byte, timestamp and ledger identity.

      mix ixway.capture_compact
      mix ixway.capture_compact --execute --seconds 60 --batch 100 --max-bytes 8000000
      mix ixway.capture_compact --restore --execute

  The default previews counts. Execution chunks legacy inline requests; when
  `IXWAY_CAPTURE_COMPRESSION=true`, it also compresses retained responses and
  chunks and deduplicates shaped upstream bodies. Enable that format only
  after every reader has been upgraded. Each transaction skips busy rows,
  bounds logical bytes and statements, and batches pause 25 ms by default.
  Re-running is safe; incompressible values and oversized rows are reported
  as scanned without conversion. Expired captures are never recreated.

  To restore the earlier storage format, disable compressed writes on every
  node, then use `--restore --execute` until both remaining counts are zero.
  The restore pass is bounded by decoded bytes and skips busy rows.

  Use the release VM or an isolated build: compiling in a checkout beneath a
  running development gateway interrupts traffic. Queues are disabled before
  this task boots, so it cannot steal unrelated jobs.
  """
  use Mix.Task
  alias Ixway.Observe.{CaptureCodec, CaptureCompact, CaptureRestore}

  @impl true
  def run(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args,
        strict: [
          execute: :boolean,
          restore: :boolean,
          seconds: :integer,
          batch: :integer,
          max_bytes: :integer,
          pause_ms: :integer
        ]
      )

    if rest != [] or invalid != [], do: Mix.raise("unsupported capture compaction argument")
    seconds = Keyword.get(opts, :seconds, 60)
    pause = Keyword.get(opts, :pause_ms, 25)

    if seconds not in 1..3600 or pause not in 0..5000,
      do: Mix.raise("invalid execution budget or pause")

    Application.load(:ixway)

    oban =
      Application.get_env(:ixway, Oban, [])
      |> Keyword.put(:queues, false)
      |> Keyword.put(:plugins, false)

    Application.put_env(:ixway, Oban, oban)
    Mix.Task.run("app.start")
    Mix.shell().info(Jason.encode!(CaptureCompact.pending()))

    if opts[:execute], do: execute(opts, seconds, pause)
  end

  defp execute(opts, seconds, pause) do
    deadline = System.monotonic_time(:millisecond) + seconds * 1000

    batch = [
      limit: Keyword.get(opts, :batch, 100),
      max_bytes: Keyword.get(opts, :max_bytes, 8_000_000)
    ]

    module = if opts[:restore], do: CaptureRestore, else: CaptureCompact
    pass({module, :captures}, batch, deadline, pause, nil, 0, 0)

    if CaptureCodec.enabled?() or opts[:restore],
      do: pass({module, :chunks}, batch, deadline, pause, <<>>, 0, 0)

    if opts[:restore], do: Mix.shell().info(Jason.encode!(CaptureRestore.pending()))
  end

  defp pass({module, kind} = work, opts, deadline, pause, cursor, converted, scanned) do
    if System.monotonic_time(:millisecond) >= deadline do
      Mix.shell().info(
        "#{kind}: budget reached; converted #{converted}, scanned #{scanned}; re-run to continue"
      )
    else
      case apply(module, kind, [Keyword.put(opts, :cursor, cursor)]) do
        {:ok, result} ->
          advance(work, opts, deadline, pause, result, converted, scanned)

        {:error, reason} ->
          Mix.raise("capture compaction rolled back: #{inspect(reason)}")
      end
    end
  end

  defp advance({module, kind}, opts, deadline, pause, result, converted, scanned) do
    converted = converted + result.converted
    scanned = scanned + result.scanned

    if result.done do
      Mix.shell().info("#{kind}: converted #{converted}, scanned #{scanned}")
    else
      Process.sleep(pause)
      pass({module, kind}, opts, deadline, pause, result.cursor, converted, scanned)
    end
  end
end
