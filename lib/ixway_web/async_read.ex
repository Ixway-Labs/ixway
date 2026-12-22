defmodule IxwayWeb.AsyncRead do
  @moduledoc """
  A page whose figures are one read off the mount: the join returns at once,
  the read runs as a `start_async` task, and the figures land when it
  finishes.

  This is `IxwayWeb.InsightsLive`'s pattern, shared by the Cost pages that
  used to read in `handle_params/3`. There, every filter keystroke and every
  preset click blocked the LiveView process for the length of the read, with
  nothing on screen to say anything was happening, and a refresh button that
  looked as if it had done nothing. Here the heading shows a loading
  indicator and disables refresh while a read is in flight, a refresh keeps
  the previous answer on screen until the next one lands, and a failed read
  says so instead of leaving stale figures that look current.

  The read is skipped on the dead render — the HTTP response is not the place
  to spend the read on a page the client is about to mount — so a page
  renders its figures only once `read_at` is set, and nothing before then
  claims "no traffic" about a window nobody has read yet.

  A read started while another is in flight supersedes it: `start_async/3`
  keys the task by name, so only the latest filter's figures are assigned.
  """

  use Phoenix.Component

  import IxwayWeb.CoreComponents, only: [icon: 1]

  require Phoenix.LiveView

  @typedoc "What a page's read function returns: the assigns its figures need."
  @type figures :: map()

  @doc "The assigns every async page starts with: nothing read, nothing loading."
  @spec init(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def init(socket), do: assign(socket, loading?: false, read_at: nil, failed: nil)

  @doc """
  Starts `read` for a connected socket — marking the page loading and
  clearing a previous failure — and leaves a disconnected one untouched.
  `read` runs in a task, so it must not close over the socket.
  """
  @spec start(socket :: Phoenix.LiveView.Socket.t(), read :: (-> figures())) ::
          Phoenix.LiveView.Socket.t()
  def start(socket, read) when is_function(read, 0) do
    if Phoenix.LiveView.connected?(socket) do
      socket
      |> assign(loading?: true, failed: nil)
      |> Phoenix.LiveView.start_async(:read, fn -> Map.put(read.(), :read_at, now()) end)
    else
      socket
    end
  end

  @doc "The page's `handle_async(:read, result, socket)`: assigns the figures, or the failure."
  @spec landed(result :: {:ok, figures()} | {:exit, term()}, Phoenix.LiveView.Socket.t()) ::
          Phoenix.LiveView.Socket.t()
  def landed({:ok, figures}, socket), do: socket |> assign(:loading?, false) |> assign(figures)

  def landed({:exit, reason}, socket),
    do: assign(socket, loading?: false, failed: reason)

  defp now, do: DateTime.utc_now()

  @doc """
  The heading's loading indicator and refresh button. Refresh is disabled
  while a read is in flight; ids are `<id>-loading` and `<id>-refresh`.
  """
  attr :id, :string, required: true
  attr :loading, :boolean, required: true
  attr :label, :string, required: true, doc: "what the read fetches, for the indicator's title"

  @spec status(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def status(assigns) do
    ~H"""
    <div class="flex items-center gap-2">
      <span
        :if={@loading}
        id={"#{@id}-loading"}
        class="loading loading-dots loading-sm text-base-content/40"
        title={"Reading #{@label}"}
      ></span>
      <button
        id={"#{@id}-refresh"}
        phx-click="refresh"
        disabled={@loading}
        class="btn btn-sm btn-ghost"
        aria-label={"Refresh #{@label}"}
      >
        <.icon name="hero-arrow-path" class="size-4" />
      </button>
    </div>
    """
  end

  @doc "The alert a failed read leaves, with the next step."
  attr :id, :string, required: true
  attr :failed, :any, required: true
  attr :label, :string, required: true

  @spec failed(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def failed(assigns) do
    ~H"""
    <div :if={@failed} id={@id} role="alert" class="alert alert-error alert-soft text-sm">
      <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
      <span>
        Reading {@label} failed. Retry with the refresh button; the server log has the reason.
      </span>
    </div>
    """
  end
end
