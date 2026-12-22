defmodule IxwayWeb.MemoryUploadWriter do
  @moduledoc """
  A LiveView upload writer that never touches the disk.

  LiveView's default writer streams an upload into a temporary file, which
  a view then reads and deletes. For a document the product has promised
  not to keep — a provider invoice read by `IxwayWeb.ReconcileLive` — even a
  short-lived file in the upload directory is a copy that outlives the
  request if the view crashes before deleting it. This writer keeps the
  chunks in the upload channel's own memory instead, and hands the whole
  file over as `%{contents: binary}` when the view consumes the entry.

  The size bound is the upload's `max_file_size`, enforced by the channel
  before a chunk reaches `write_chunk/2`, so memory held here is bounded by
  the same number the page states. A cancelled upload drops its chunks.

      allow_upload(socket, :invoice,
        accept: ~w(.csv),
        max_file_size: 5_000_000,
        writer: fn _name, _entry, _socket -> {IxwayWeb.MemoryUploadWriter, []} end
      )
  """

  @behaviour Phoenix.LiveView.UploadWriter

  @impl true
  def init(_opts), do: {:ok, %{chunks: [], contents: nil}}

  @impl true
  def write_chunk(data, state), do: {:ok, %{state | chunks: [data | state.chunks]}}

  # Joined once, when the last chunk has arrived, rather than on every
  # `meta/1` call.
  @impl true
  def close(state, :done) do
    contents = state.chunks |> Enum.reverse() |> IO.iodata_to_binary()
    {:ok, %{state | chunks: [], contents: contents}}
  end

  def close(state, _reason), do: {:ok, %{state | chunks: [], contents: nil}}

  @impl true
  def meta(state), do: %{contents: state.contents}
end
