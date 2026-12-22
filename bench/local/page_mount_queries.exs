defmodule Ixway.LocalBench.PageMountQueries do
  @moduledoc false

  # Only the disposable fixture attaches these handlers. The browser finishes the
  # query-count pass and waits for detach before starting its latency warm-up.
  def start!(dir) do
    File.mkdir!(dir)

    events = [
      [:phoenix, :live_view, :mount, :start],
      [:phoenix, :live_view, :mount, :stop],
      [:phoenix, :live_view, :mount, :exception],
      [:ixway, :repo, :query]
    ]

    :ok = :telemetry.attach_many(__MODULE__, events, &__MODULE__.count/4, dir)

    Task.start_link(fn ->
      wait_for_browser(dir)
      :ok = :telemetry.detach(__MODULE__)
      File.touch!(Path.join(dir, "detached"))
    end)
  end

  defp wait_for_browser(dir) do
    unless File.exists?(Path.join(dir, "done")) do
      Process.sleep(50)
      wait_for_browser(dir)
    end
  end

  def count([:phoenix, :live_view, :mount, :start], _, _, _) do
    Process.put(__MODULE__, [0 | Process.get(__MODULE__, [])])
  end

  def count([:ixway, :repo, :query], _, _, _) do
    case Process.get(__MODULE__) do
      [n | rest] -> Process.put(__MODULE__, [n + 1 | rest])
      _ -> :ok
    end
  end

  def count([:phoenix, :live_view, :mount, event], _, %{socket: socket}, dir) do
    case Process.get(__MODULE__) do
      [n | rest] ->
        Process.put(__MODULE__, rest)
        if event == :stop and is_binary(socket.id), do: record(dir, socket, n)

      _ ->
        :ok
    end
  end

  defp record(dir, socket, n) do
    # The HTML root ID is carried across the socket join. A second mount for the
    # same phase is ambiguous; the reader rejects files containing multiple counts.
    id = :crypto.hash(:sha256, socket.id) |> Base.encode16(case: :lower)
    phase = if Phoenix.LiveView.connected?(socket), do: "socket", else: "http"
    File.write!(Path.join(dir, id <> "." <> phase), [Integer.to_string(n), "\n"], [:append])
  end
end
