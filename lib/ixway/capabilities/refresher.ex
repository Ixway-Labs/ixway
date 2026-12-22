defmodule Ixway.Capabilities.Refresher do
  @moduledoc """
  Keeps this node's `Ixway.Gateway.CapabilityScores` table filled from
  `capability_current` (ADR-0084 decision 6).

  Two triggers, one warm:

  * **Boot.** A `handle_continue` warm, tolerant of a down database:
    `Ixway.Capabilities.warm/0` logs and leaves the table empty, which is the
    OSS default.
  * **The signal.** `Ixway.Capabilities.RefreshWorker` broadcasts
    `{Ixway.Capabilities, :refresh}` on `Ixway.Capabilities.topic/0` every
    fifteen minutes. The cron job runs on one node and the table is per node,
    so every node — the one that ran the job included — reloads its own copy
    here.

  The warm runs in this process. It is one small query, the signal is rare,
  and nothing else waits on this process.

  It lives under `Ixway.Capabilities` rather than beside the table under
  `Ixway.Gateway` for the reason `Ixway.Capabilities.warm/0` does: it reads
  Postgres, and `.reach.exs` forbids that under `Ixway.Gateway.*`.

  ## Off in the test environment

  Under `warm_caches: false` neither the boot warm nor the signal runs,
  because the SQL sandbox forbids a query outside a checkout. A test starts
  its own with `events: true` to opt in.
  """

  use GenServer

  alias Ixway.Capabilities

  @doc "Starts the local score refresher and subscribes it to capability updates."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {server_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, Keyword.put_new(server_opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    warm? = Application.get_env(:ixway, :warm_caches, true)
    Phoenix.PubSub.subscribe(Ixway.PubSub, Capabilities.topic())
    state = %{events?: Keyword.get(opts, :events, warm?)}

    if warm?, do: {:ok, state, {:continue, :warm}}, else: {:ok, state}
  end

  @impl true
  def handle_continue(:warm, state) do
    _ = Capabilities.warm()
    {:noreply, state}
  end

  @impl true
  def handle_info({Capabilities, :refresh}, %{events?: true} = state) do
    _ = Capabilities.warm()
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}
end
