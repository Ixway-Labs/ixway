defmodule Ixway.Operator.RuntimeSettings do
  @moduledoc "Applies settings whose owning runtime exposes a safe live reconfiguration API."
  use GenServer

  alias Ixway.Observe.Extract

  alias Ixway.Operator.{
    ConfiguredOban,
    MailerConfig,
    Secrets,
    SecretsCache,
    Settings,
    SettingsCache
  }

  @queues %{
    "jobs.default_concurrency" => :default,
    "jobs.derive_concurrency" => :derive,
    "jobs.extract_concurrency" => :extract,
    "jobs.intel_concurrency" => :intel,
    "jobs.inference_batch_concurrency" => :inference_batch
  }

  @doc "Starts the process that applies supported setting changes to running services."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    Phoenix.PubSub.subscribe(Ixway.PubSub, SettingsCache.topic())
    Phoenix.PubSub.subscribe(Ixway.PubSub, SecretsCache.topic())
    :ok = MailerConfig.apply()
    {:ok, %{}}
  end

  @impl true
  def handle_info({SettingsCache, _origin, {:changed, key}}, state) do
    # A queues:false node (or a manually stopped queue) must not crash or
    # start consuming jobs just because another operator saved a limit.
    with queue when not is_nil(queue) <- @queues[key],
         pid when is_pid(pid) <- Oban.Registry.whereis(Oban, {:producer, Atom.to_string(queue)}) do
      :ok =
        Oban.scale_queue(
          queue: queue,
          limit: ConfiguredOban.limit(queue, Settings.value!(key)),
          local_only: true
        )
    end

    if key == "extract.backend", do: follow_extract_backend()
    if String.starts_with?(key, "mailer."), do: MailerConfig.apply()

    {:noreply, state}
  end

  def handle_info({Secrets, _origin, {:changed, _name}}, state) do
    :ok = MailerConfig.apply()
    {:noreply, state}
  end

  # `ConfiguredOban` starts `extract` paused on a node with no labeling
  # backend named; a backend saved or removed later resumes or pauses it.
  # Only a queue this node runs, and never on a draining node, whose queues
  # `Ixway.Drain` paused on purpose. Re-reading the resolution rather than the
  # event keeps it idempotent: an environment backend outranks the store.
  defp follow_extract_backend do
    if is_pid(Oban.Registry.whereis(Oban, {:producer, "extract"})) and
         not Ixway.Drain.draining?() do
      if Extract.backend_named?(),
        do: :ok = Oban.resume_queue(queue: :extract, local_only: true),
        else: :ok = Oban.pause_queue(queue: :extract, local_only: true)
    end
  end
end
