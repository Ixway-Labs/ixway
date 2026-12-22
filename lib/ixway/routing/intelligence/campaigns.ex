defmodule Ixway.Routing.Intelligence.Campaigns do
  @moduledoc "Audited campaign lifecycle, leased serving projection and automatic guardrail stops."
  use GenServer
  import Ecto.Query
  alias Ixway.Gateway.Registry
  alias Ixway.Gateway.Routing.SystemOne.{CampaignCache, Observer}
  alias Ixway.Repo

  alias Ixway.Routing.Intelligence.Archive

  alias Ixway.Routing.Intelligence.{
    Campaign,
    CampaignEvent,
    CampaignReport,
    Config,
    Qualification
  }

  @topic "ixway:system_one:campaigns"

  @doc "Starts the campaign cache refresh and guardrail monitor."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    Phoenix.PubSub.subscribe(Ixway.PubSub, @topic)
    active = Application.get_env(:ixway, :warm_caches, true)
    if active, do: send(self(), :sweep)
    {:ok, %{active: active, ticks: 0}}
  end

  @impl true
  def handle_info(:sweep, state) do
    Process.send_after(self(), :sweep, 10_000)
    refresh()
    if rem(state.ticks, 6) == 5, do: monitor()
    {:noreply, %{state | ticks: state.ticks + 1}}
  rescue
    _ -> {:noreply, state}
  end

  def handle_info(:changed, %{active: true} = state) do
    refresh()
    {:noreply, state}
  rescue
    _ -> {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  @doc "Returns up to one hundred campaigns, newest first."
  @spec list() :: [Campaign.t()]
  def list, do: Repo.all(from c in Campaign, order_by: [desc: c.inserted_at], limit: 100)

  @doc "Replaces this node’s serving projection with campaigns that have not stopped."
  @spec refresh() :: :ok
  def refresh do
    Repo.all(from c in Campaign, where: c.phase != "stopped", limit: 32)
    |> CampaignCache.replace()
  end

  @doc "Returns the initial settings for a campaign draft."
  @spec defaults() :: map()
  def defaults do
    %{
      "purpose" => "combined",
      "capable" => "frontier",
      "efficient" => "standard",
      "fraction" => 0.1,
      "min_labels" => 30,
      "max_brier" => 0.15,
      "min_units" => 30,
      "min_outcome_coverage" => 0.9,
      "max_quality_loss" => 0.05,
      "min_cost_improvement" => 0.05,
      "max_p95_ms" => 120_000,
      "max_error_rate" => 0.05,
      "window_hours" => 24,
      "unit_kind" => "session",
      "rubric" => "task-completion@1",
      "outcome_name" => "task_success"
    }
  end

  @doc "Freezes the incumbent and evaluation profile for a new campaign and records the initiating actor."
  @spec create(map(), binary() | nil) :: {:ok, Campaign.t()} | {:error, term()}
  def create(params, actor_id) do
    with {:ok, config} <- configuration(params),
         {:ok, intent} <- Registry.intent(params["intent"]),
         {:ok, profile} <- Config.fetch(params["profile"]),
         true <- profile["enabled"] and Config.allowed?(profile, intent.residency),
         false <- match?({Ixway.Gateway.Routing.SystemOne, _}, intent.strategy) do
      frozen =
        Map.merge(config, %{
          "profile" => params["profile"],
          "profile_revision" => Config.fingerprint(profile),
          "incumbent_revision" => Observer.incumbent_revision(intent)
        })

      insert_campaign(intent.name, frozen, actor_id)
      |> publish()
    else
      _ -> {:error, :invalid_campaign}
    end
  end

  defp insert_campaign(intent_name, frozen, actor_id) do
    Repo.transaction(fn ->
      lock()

      if Repo.aggregate(from(c in Campaign, where: c.phase != "stopped"), :count) >= 32,
        do: Repo.rollback(:campaign_limit)

      if Repo.exists?(
           from c in Campaign, where: c.intent == ^intent_name and c.phase != "stopped"
         ),
         do: Repo.rollback(:already_active)

      row =
        Repo.insert!(%Campaign{
          intent: intent_name,
          config: frozen,
          phase_started_at: DateTime.utc_now()
        })

      event(row, actor_id, "created", %{"config" => frozen})
      row
    end)
  end

  @doc "Changes the phase against the expected revision and records the actor and reason."
  @spec transition(String.t(), String.t(), integer(), binary() | nil, String.t() | nil) :: tuple()
  def transition(id, phase, revision, actor_id, reason \\ nil) do
    Repo.transaction(fn ->
      lock()
      row = Repo.get!(Campaign, id)
      if row.revision != revision, do: Repo.rollback(:changed)
      evidence = authorize(row, phase)

      row =
        row
        |> Ecto.Changeset.change(
          phase: phase,
          revision: row.revision + 1,
          phase_started_at: DateTime.utc_now(),
          stop_reason: reason
        )
        |> Repo.update!()

      event(row, actor_id, phase, evidence)
      row
    end)
    |> publish()
  end

  defp authorize(%{phase: phase}, "stopped") when phase != "stopped", do: %{}

  defp authorize(%{phase: "shadow"} = row, "canary") do
    check_revision!(row)
    evidence = Qualification.for_campaign(row)
    if evidence.qualified, do: evidence, else: Repo.rollback({:qualification_required, evidence})
  end

  defp authorize(%{phase: "canary"} = row, "active") do
    check_revision!(row)
    evidence = CampaignReport.run(row)

    if evidence.promotion.allowed,
      do: evidence.promotion,
      else: Repo.rollback({:evidence_required, evidence.promotion})
  end

  defp authorize(_, _), do: Repo.rollback(:invalid_transition)

  defp check_revision!(row) do
    unless current?(row), do: Repo.rollback(:configuration_changed)
  end

  @doc "Checks that the incumbent and enabled evaluation profile still match the frozen revisions."
  @spec current?(Campaign.t()) :: boolean()
  def current?(row) do
    with {:ok, intent} <- Registry.intent(row.intent),
         {:ok, profile} <- Config.fetch(row.config["profile"]) do
      profile["enabled"] and
        Observer.incumbent_revision(intent) == row.config["incumbent_revision"] and
        Config.fingerprint(profile) == row.config["profile_revision"]
    else
      _ -> false
    end
  end

  @doc "Stops serving campaigns that violate guardrails or lose their configuration and archives expired evidence."
  @spec monitor() :: :ok
  def monitor do
    for row <- Repo.all(from c in Campaign, where: c.phase in ["canary", "active"], limit: 32) do
      reason =
        if current?(row),
          do: CampaignReport.run(row).guardrail_stop,
          else: "configuration_changed"

      if reason, do: transition(row.id, "stopped", row.revision, nil, reason)
    end

    Archive.expired()
    :ok
  end

  @doc "Lists the campaign’s recorded transitions, newest first."
  @spec events(String.t()) :: [CampaignEvent.t()]
  def events(id),
    do:
      Repo.all(
        from e in CampaignEvent,
          where: e.campaign_id == ^id,
          order_by: [desc: e.inserted_at],
          limit: 50
      )

  defp event(row, actor, action, evidence) do
    Repo.insert!(%CampaignEvent{
      campaign_id: row.id,
      actor_id: actor,
      action: action,
      evidence: evidence,
      inserted_at: DateTime.utc_now()
    })
  end

  defp lock, do: Repo.query!("SELECT pg_advisory_xact_lock(81473, 123)")

  defp publish({:ok, row}) do
    refresh()
    Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, :changed)
    {:ok, row}
  end

  defp publish(other), do: other

  defp configuration(params) do
    defaults = defaults()
    config = Map.new(defaults, fn {key, default} -> {key, cast(params[key], default)} end)

    valid =
      Enum.all?([
        config["purpose"] in ~w(answer task combined),
        config["capable"] in ~w(light standard frontier),
        config["efficient"] in ~w(light standard frontier),
        config["capable"] != config["efficient"],
        numeric_limits?(config),
        config["unit_kind"] in ~w(session task trace),
        text?(config["rubric"]),
        text?(config["outcome_name"])
      ])

    if valid, do: {:ok, config}, else: {:error, :invalid_limits}
  end

  defp numeric_limits?(config) do
    Enum.all?(
      [
        {"fraction", 0.01, 0.5},
        {"min_labels", 10, 10_000},
        {"min_units", 10, 10_000},
        {"max_brier", 0.001, 0.25},
        {"min_outcome_coverage", 0.5, 1},
        {"max_quality_loss", 0, 0.2},
        {"min_cost_improvement", 0, 0.9},
        {"max_p95_ms", 1, 3_600_000},
        {"max_error_rate", 0, 0.5},
        {"window_hours", 1, 168}
      ],
      fn {key, low, high} -> bounded?(config[key], low, high) end
    )
  end

  defp cast(nil, default), do: default

  defp cast(value, default) when is_integer(default) and is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp cast(value, default) when is_integer(default) and not is_integer(value), do: nil

  defp cast(value, default) when is_number(default) and is_binary(value) do
    case Float.parse(value) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp cast(value, _), do: value
  defp bounded?(n, low, high), do: is_number(n) and n >= low and n <= high
  defp text?(s), do: is_binary(s) and byte_size(s) in 1..128
end
