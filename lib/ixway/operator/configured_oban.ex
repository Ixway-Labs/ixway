defmodule Ixway.Operator.ConfiguredOban do
  @moduledoc "Starts Oban after the settings cache has warmed, with persisted queue limits."

  alias Ixway.Observe.Extract
  alias Ixway.Operator.Settings

  @doc "Starts Oban with persisted queue limits applied to the deployment configuration."
  @spec start_link(term()) :: {:ok, pid()} | {:error, term()}
  def start_link(_opts) do
    config = Application.fetch_env!(:ixway, Oban)
    Oban.start_link(Keyword.put(config, :queues, queues(Keyword.fetch!(config, :queues))))
  end

  # `queues: false` is the "not a second Oban node" switch a dev-env task
  # flips before `app.start` (AGENTS.md, `mix ixway.cache_truth`); it starts
  # Oban with no queues and never consults the persisted limits.
  @doc false
  @spec queues(false | keyword()) :: false | keyword()
  def queues(false) do
    _ = ceilings!()
    false
  end

  def queues(queues) when is_list(queues) do
    queues
    |> put_limit(:default, "jobs.default_concurrency")
    |> put_limit(:derive, "jobs.derive_concurrency")
    |> put_limit(:extract, "jobs.extract_concurrency")
    |> put_limit(:intel, "jobs.intel_concurrency")
    |> put_limit(:inference_batch, "jobs.inference_batch_concurrency")
    |> pause_extract(Extract.backend_named?())
    |> cap_queues()
    |> pause_for_drain()
  end

  @doc "Resolves a shared worker setting under this node's deployment-owned ceiling."
  @spec limit(queue :: atom(), value :: pos_integer()) :: pos_integer()
  def limit(queue, value) when is_atom(queue) and is_integer(value) and value > 0,
    do: min(value, Keyword.get(ceilings!(), queue, value))

  defp cap_queues(queues) do
    ceilings = ceilings!()

    Enum.map(queues, &cap_queue(&1, ceilings))
  end

  defp cap_queue({queue, options}, ceilings) do
    case Keyword.fetch(ceilings, queue) do
      {:ok, ceiling} -> {queue, cap_options(options, ceiling)}
      :error -> {queue, options}
    end
  end

  defp cap_options(options, ceiling) when is_list(options),
    do: Keyword.update!(options, :limit, &min(&1, ceiling))

  defp cap_options(limit, ceiling), do: min(limit, ceiling)

  defp ceilings! do
    ceilings = Application.get_env(:ixway, __MODULE__, []) |> Keyword.get(:queue_ceilings, [])

    if Keyword.keyword?(ceilings) and
         length(Enum.uniq_by(ceilings, &elem(&1, 0))) == length(ceilings) and
         Enum.all?(ceilings, fn {queue, limit} ->
           is_atom(queue) and queue not in [nil, true, false] and is_integer(limit) and limit > 0
         end) do
      ceilings
    else
      raise ArgumentError,
            "queue_ceilings must be unique queue names with positive integer limits"
    end
  end

  defp pause_for_drain(queues) do
    if Ixway.Drain.draining?() do
      Enum.map(queues, &pause_queue/1)
    else
      queues
    end
  end

  defp pause_queue({queue, options}) when is_list(options),
    do: {queue, Keyword.put(options, :paused, true)}

  defp pause_queue({queue, limit}), do: {queue, [limit: limit, paused: true]}

  # Every configuration declares `extract`, but a node with no labeling
  # backend named must not take labeling work, so the queue starts paused
  # there. The backend is a runtime setting (`extract.backend`) an operator
  # can save in Configure, so the queue is paused rather than left out: when
  # a backend is named later, `Ixway.Operator.RuntimeSettings` resumes it.
  defp pause_extract(queues, true), do: queues

  defp pause_extract(queues, false) do
    if Keyword.has_key?(queues, :extract) do
      Keyword.update!(queues, :extract, fn
        options when is_list(options) -> Keyword.put(options, :paused, true)
        limit -> [limit: limit, paused: true]
      end)
    else
      queues
    end
  end

  # A saved limit overrides only the limit, never pause/cooldown/engine options,
  # and only for a queue this node's configuration runs. Adding an absent one
  # would start a queue the node's configuration left off on purpose — a
  # `mix` task's `queues: false`, or a composed release's own list.
  defp put_limit(queues, queue, setting) do
    if Keyword.has_key?(queues, queue) do
      limit = Settings.value!(setting)

      Keyword.update!(queues, queue, fn
        options when is_list(options) -> Keyword.put(options, :limit, limit)
        _integer -> limit
      end)
    else
      queues
    end
  end

  # Oban is a supervisor and stops its queues in an orderly way: each waits
  # up to `shutdown_grace_period` for its running jobs. As a default (worker)
  # child it was killed after 5s whatever that grace said, leaving its queues
  # stopping in an orphaned subtree while the repo went away beneath them. So
  # the child is a supervisor, given the grace plus a second (ADR-0176).
  @shutdown_slack_ms 1_000

  @doc "Builds the supervision child with enough shutdown time for the configured drain period."
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(opts) do
    grace =
      :ixway
      |> Application.fetch_env!(Oban)
      |> Keyword.get(:shutdown_grace_period, :timer.seconds(15))

    Supervisor.child_spec(
      %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :supervisor},
      shutdown: grace + @shutdown_slack_ms
    )
  end
end
