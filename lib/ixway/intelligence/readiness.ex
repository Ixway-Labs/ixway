defmodule Ixway.Intelligence.Readiness do
  @moduledoc """
  Runtime prerequisites for Ixway's optional inference features. The Setup
  board and Intelligence settings share this projection. Configuration and
  worker availability establish readiness; synthetic and observed outcomes
  remain independent evidence.

  Each row also names its key configuration (`config`): the model and
  connection the feature uses, or `nil` when it has none to show. It is a
  label read from the same settings, never an input to the state.
  """
  alias Ixway.{Access, ManagedPolicy}
  alias Ixway.Ask.Config, as: AskConfig
  alias Ixway.Gateway.Keys
  alias Ixway.Gateway.Routing.{Classifier, Escalation, SystemOne, TaskIntent}
  alias Ixway.Intel.Models, as: IntelModels
  alias Ixway.Intelligence.{Connections, ModelRoute}
  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.Backend.HTTP
  alias Ixway.Observe.Extract.DecisionConfig
  alias Ixway.Operator.Settings
  alias Ixway.Routing.Intelligence.Config, as: JudgeConfig

  @type state :: :ready | :needs_setup | :off
  @type row :: %{
          id: String.t(),
          title: String.t(),
          state: state(),
          detail: String.t(),
          config: String.t() | nil,
          fix: %{path: String.t(), label: String.t()} | nil,
          action: {:create_key, String.t()} | nil
        }

  @doc "The roles whose key a row may offer to create: ixway's own, never a client's."
  @spec key_roles() :: [String.t()]
  def key_roles, do: ~w(extraction classification ask)

  @doc "The feature states this caller may inspect. Reading never contacts an endpoint."
  @spec rows(scope :: term()) :: [row()]
  def rows(scope) do
    if Access.authorize(scope, :configure_intelligence) == :ok do
      case ManagedPolicy.managed?() do
        true -> managed_rows()
        false -> configuration_rows(Access.allowed?(scope, :configure_gateway))
      end
    else
      []
    end
  end

  @doc "Deployment-wide aggregate for standalone onboarding. Only a state leaves this read."
  @spec summary() :: state()
  def summary do
    rows = if ManagedPolicy.managed?(), do: managed_rows(), else: configuration_rows(true)
    summarize(rows)
  end

  @doc "Independent features count only when chosen. Explore is usable without inference."
  @spec summarize(rows :: [row()]) :: state()
  def summarize(rows) do
    states = for row <- rows, row.id != "explore", do: row.state

    cond do
      :needs_setup in states -> :needs_setup
      :ready in states -> :ready
      true -> :off
    end
  end

  defp configuration_rows(can_read_routing?) do
    labels = labels()
    rows = [labels, sessions(labels), categories(labels), ask(), explore(), fingerprints()]
    rows = if can_read_routing?, do: rows ++ [routing()], else: rows
    Enum.map(rows, &%{&1 | config: config(&1)})
  end

  # Host credentials, node tunables and unpublished endpoint names stay out of
  # the tenant surface, including in repair links. Only disclose visible choices.
  defp managed_rows do
    for {key, check} <- [{"ask.enabled", &ask/0}, {"extract.backend", &labels/0}],
        ManagedPolicy.visible?(key) do
      row = check.()

      detail =
        case row.state do
          :off -> "#{row.title} is off."
          :needs_setup -> "#{row.title} is waiting on host-managed inference setup."
          :ready -> "#{row.title} is configured. Your host manages the inference connection."
        end

      %{row | fix: nil, action: nil, detail: detail, config: nil}
    end
  end

  ## Turn and tool-call labels

  defp labels do
    title = "Turn & tool-call labels"

    case HTTP.config(:backend) do
      backend when backend in [nil, :off] ->
        off("labels", title, "Turns and tool calls show no description.",
          fix: fix("labeling", "setting-extract-backend", "Choose labeling backend")
        )

      backend ->
        case Extract.configured_backend() do
          :off ->
            {detail, opts} = missing(backend)
            needs("labels", title, detail, opts)

          {:ok, _module} ->
            label_data(title, backend)
        end
    end
  end

  # What a chosen backend still lacks, in the order `configured_backend/0`
  # asks for it.
  defp missing(:self), do: missing_self("extraction", "labeling key")
  defp missing(direct) when direct in [:openai, :anthropic], do: missing_direct()

  defp missing(:ladder) do
    if Ixway.Intel.configured?(),
      do: missing_escalation(HTTP.config(:escalation)),
      else:
        {"Local fingerprints first is chosen, but local fingerprinting is off, so nothing is labeled.",
         fix: fix("local", "setting-intel-embedder", "Set up local fingerprinting")}
  end

  defp missing(_module), do: {"The labeling backend is incomplete.", []}

  defp missing_escalation(escalation) when escalation in [nil, :off],
    do:
      {"Choose where a turn goes when local fingerprints are not confident.",
       fix: fix("labeling", "setting-extract-escalation", "Choose")}

  defp missing_escalation(:self), do: missing_self("classification", "escalation key")
  defp missing_escalation(_direct), do: missing_direct()

  defp missing_self(role, noun) do
    model = HTTP.config(:model)

    cond do
      blank?(model) ->
        {"Choose a labeling route.", fix: fix("labeling", "setting-extract-model", "Choose")}

      Connections.private?(model) and Connections.target(model, role) == :error ->
        {"The saved labeling assignment is stale or unavailable. Review its connection and assign it again.",
         fix: fix("labeling", "setting-extract-model", "Review labeling route")}

      # Another gateway refuses this node's keys; only its own credential works.
      HTTP.remote_gateway_url() ->
        {"Another gateway's address is set, but no gateway credential is, so labeling is off.",
         fix: fix("labeling", "setting-#{credential_dom(role)}", "Set credential")}

      true ->
        {"No active #{noun} (role: #{role}), so labeling is off.",
         fix: fix("labeling", "labeling-key", "Show"), action: {:create_key, role}}
    end
  end

  defp credential_dom("classification"), do: "extract-classification_key_secret"
  defp credential_dom(_extraction), do: "extract-gateway_key_secret"

  defp missing_direct do
    if blank?(HTTP.config(:model)),
      do: {"Choose a model.", fix: fix("labeling", "setting-extract-model", "Choose")},
      else:
        {"Set the provider endpoint.",
         fix: fix("labeling", "setting-extract-base_url", "Set endpoint")}
  end

  # A labeler that runs still needs something to read: stored bodies, or the
  # ephemeral tier's bytes in memory.
  defp label_data(title, backend) do
    case stored(title, backend) do
      %{state: :ready} = configured -> label_runtime(configured, backend)
      blocked -> blocked
    end
  end

  defp label_runtime(row, backend) do
    if label_route?(backend) do
      queue_state(row, Oban.check_queue(Oban, queue: :extract))
    else
      needs(
        row.id,
        row.title,
        "#{display_model(HTTP.config(:model))} has no current labeling route. Review its connection and assignment.",
        fix: fix("labeling", "setting-extract-model", "Choose a route")
      )
    end
  end

  defp queue_state(row, nil),
    do:
      needs(
        row.id,
        row.title,
        "This node has no labeling queue. Check the nodes assigned to labeling.",
        []
      )

  defp queue_state(row, %{paused: true}),
    do:
      needs(
        row.id,
        row.title,
        "This node’s labeling queue is paused. Check the nodes assigned to labeling.",
        []
      )

  defp queue_state(row, _running), do: row

  defp label_route?(:ladder), do: label_route?(HTTP.config(:escalation))

  defp label_route?(:self) do
    model = HTTP.config(:model)
    role = if HTTP.config(:backend) == :ladder, do: "classification", else: "extraction"

    cond do
      HTTP.remote_gateway_url() ->
        true

      Connections.private?(model) ->
        match?({:ok, _}, Connections.target(model, role))

      true ->
        match?({:ok, _}, ModelRoute.preview(model, role))
    end
  end

  defp label_route?(_direct), do: true

  defp stored(title, backend) do
    capture? = Settings.value!("gateway.raw_capture") == true

    cond do
      capture? ->
        ready("labels", title, "Labeled by #{labeler(backend)}.")

      Extract.ephemeral_tier?() ->
        ready(
          "labels",
          title,
          "Turns and tool calls are labeled from memory by #{labeler(backend)}."
        )

      true ->
        needs(
          "labels",
          title,
          "Bodies are not stored, so labeling has nothing to read. Label from memory, or store bodies under Data & Privacy.",
          fix: fix("labeling", "setting-extract-ephemeral", "Label from memory")
        )
    end
  end

  defp labeler(:self), do: "#{display_model(HTTP.config(:model))} through ixway"
  defp labeler(:ladder), do: "local fingerprints, then #{display_model(HTTP.config(:model))}"
  defp labeler(direct), do: "#{HTTP.config(:model)} at #{direct}"

  defp display_model("ixway-intelligence/" <> rest) do
    name = rest |> String.split("/", parts: 2) |> hd()

    case Connections.list()[name] do
      %{"model" => model} -> "#{model} on #{name}"
      _missing -> "the #{name} Intelligence connection"
    end
  end

  defp display_model(model), do: model

  ## Session summaries

  defp sessions(labels) do
    title = "Session summaries"

    cond do
      not Extract.session_tier?() ->
        off("sessions", title, "Sessions show no summary or outcome.",
          fix: fix("labeling", "setting-extract-session_tier", "Allow session summaries")
        )

      # Allowed by default (ADR-0279), so with labeling off this row is off
      # for the same reason labels are, not a separate setup task.
      labels.state == :off ->
        off("sessions", title, "Allowed, but labeling is off.", fix: labels.fix)

      labels.state != :ready ->
        needs("sessions", title, "Allowed, but they wait on turn labels.", fix: labels.fix)

      true ->
        ready("sessions", title, "Settled sessions get a summary and an outcome.")
    end
  end

  ## Categories

  defp categories(labels) do
    policy = Settings.value!("extract.decisions")

    if is_map(policy) and policy["enabled"] == true,
      do: system_one(policy, labels),
      else: from_labeling_model(labels)
  end

  defp from_labeling_model(%{state: :ready}),
    do: ready("categories", "Categories", "From the labeling model.")

  defp from_labeling_model(%{state: :off}),
    do:
      off("categories", "Categories", "Sessions show no activity, domain or outcome.",
        fix: fix("labeling", "setting-extract-backend", "Choose labeling backend")
      )

  defp from_labeling_model(labels),
    do: needs("categories", "Categories", "They wait on turn labels.", fix: labels.fix)

  # System One classifies the digests labeling builds, so it waits on labels.
  defp system_one(policy, labels) do
    name = policy["profile"]
    keys = List.wrap(policy["key_ids"])
    scope = DecisionConfig.scope(policy)

    case is_binary(name) && JudgeConfig.fetch(name) do
      _any when labels.state == :off ->
        needs(
          "categories",
          "Categories",
          "System One is chosen, but it classifies what labeling reads, and labeling is not running.",
          fix: labels.fix
        )

      {:ok, %{"enabled" => true}} when scope == "keys" and keys == [] ->
        needs(
          "categories",
          "Categories",
          "System One is limited to selected keys, and none is selected.",
          fix: fix("categories", "categories-keys", "Choose keys")
        )

      {:ok, %{"enabled" => true}} when labels.state == :needs_setup ->
        needs("categories", "Categories", "System One waits on the labeling configuration.",
          fix: labels.fix
        )

      {:ok, %{"enabled" => true}} ->
        ready("categories", "Categories", "From System One (#{name}), #{coverage(scope, keys)}.")

      _missing_or_off ->
        needs(
          "categories",
          "Categories",
          "System One connection #{name || "—"} is missing or off, so categories come from the labeling model.",
          fix: fix("categories", "categories-connection", "Choose a connection")
        )
    end
  end

  defp coverage("keys", [_one]), do: "for 1 key"
  defp coverage("keys", keys), do: "for #{length(keys)} keys"
  defp coverage(_all, _keys), do: "for every key"

  ## Ask and Explore

  defp ask do
    prerequisites = AskConfig.prerequisites()

    case Enum.find(prerequisites, &(not &1.met?)) do
      nil ->
        model = Enum.find_value(prerequisites, &(&1.id == :model && &1.model))
        ready("ask", "Ask", "Configured to answer with #{display_model(model)}.")

      missing ->
        ask_missing(missing)
    end
  end

  defp ask_missing(%{id: :enabled}),
    do:
      off("ask", "Ask", "No questions answered from your data.",
        fix: fix("ask", "setting-ask-enabled", "Turn on Ask")
      )

  defp ask_missing(%{id: :query}),
    do:
      needs("ask", "Ask", "Data Explorer and the query API are off, so Ask cannot query.",
        fix: fix("ask", "setting-query-enabled", "Turn on")
      )

  defp ask_missing(%{id: :model}),
    do:
      needs("ask", "Ask", "Choose an Ask model.", fix: fix("ask", "setting-ask-model", "Choose"))

  defp ask_missing(%{id: :key}),
    do:
      needs("ask", "Ask", "No active Ask key (role: ask), so Ask is off.",
        action: {:create_key, "ask"}
      )

  defp ask_missing(%{id: :route, model: model}),
    do:
      needs(
        "ask",
        "Ask",
        "#{display_model(model)} has no current route. Review its connection and assignment.",
        fix: fix("ask", "setting-ask-model", "Choose")
      )

  defp ask_missing(%{id: :tools, backend_id: backend}),
    do:
      needs(
        "ask",
        "Ask",
        "#{display_model(backend || "Its backend")} makes no tool calls; let Ask fall back to one query.",
        fix: fix("ask", "setting-ask-mode", "Change mode")
      )

  defp explore do
    title = "Data Explorer & query API"

    if Settings.value!("query.enabled"),
      do: ready("explore", title, "Read-only queries are answered."),
      else:
        off("explore", title, "Data Explorer, the query API and Ask refuse every query.",
          fix: fix("ask", "setting-query-enabled", "Turn on")
        )
  end

  ## Local fingerprinting

  @doc """
  Local fingerprinting's row on its own, for its settings page. The detail
  names the one field still missing, and for a listed model the pinned
  revision to choose (`Ixway.Intel.Models`).
  """
  @spec fingerprints() :: row()
  def fingerprints do
    title = "Local fingerprinting"
    repo = Settings.value!("intel.model_repo")

    cond do
      Ixway.Intel.embedder() == Ixway.Intel.Embedder.Serving and
          :pg.get_members(Nx.Serving.PG, Ixway.Intel.Serving) == [] ->
        needs(
          "fingerprints",
          title,
          "#{repo} is configured but no fingerprint worker on this node reaches a running model. " <>
            "It starts after the next restart and downloads its weights first; " <>
            "if it stays here, check serving placement.",
          fix: fix("local", "setting-intel-serve", "Check serving placement")
        )

      Ixway.Intel.configured?() ->
        ready("fingerprints", title, "#{repo} is configured and serving.")

      Settings.value!("intel.embedder") == "serving" and blank?(repo) ->
        needs("fingerprints", title, "Local fingerprinting is on but has no embedding model.",
          fix: fix("local", "setting-intel-model_repo", "Choose a model")
        )

      Settings.value!("intel.embedder") == "serving" ->
        needs("fingerprints", title, missing_revision(repo),
          fix: fix("local", "setting-intel-model_revision", "Pin a revision")
        )

      true ->
        off("fingerprints", title, "No recurring-work report and no local-first labeling.",
          fix: fix("local", "setting-intel-embedder", "Turn on")
        )
    end
  end

  defp missing_revision(repo) do
    case IntelModels.find(repo) do
      nil ->
        "Pinned model revision is empty. Enter the commit hash of #{repo} to fingerprint with."

      model ->
        "Pinned model revision is empty. Choose the recommended revision " <>
          "(#{String.slice(model.revision, 0, 7)}) for #{model.label}."
    end
  end

  defp routing do
    title = "Routing assistance"

    active =
      for %{strategy: {module, opts}} <- Ixway.Gateway.Registry.intents(),
          judge_selected?(module, opts),
          do: {module, opts}

    cond do
      active == [] ->
        off(
          "routing",
          title,
          "Routing uses its configured policies. No routing judge is assigned.",
          []
        )

      Enum.any?(active, &(not judge_available?(&1))) ->
        needs(
          "routing",
          title,
          "A routing profile is missing its judge connection, model or internal key.",
          fix: %{path: "/configure/routing?tab=profiles", label: "Review profiles"}
        )

      true ->
        ready("routing", title, "At least one routing profile has a configured judge.")
    end
  end

  defp judge_selected?(Classifier, opts), do: Keyword.get(opts, :call, :deferred) != :off
  defp judge_selected?(Escalation, opts), do: Keyword.get(opts, :call, :off) != :off
  defp judge_selected?(SystemOne, _opts), do: true

  defp judge_selected?(TaskIntent, opts),
    do: is_binary(opts[:judge]) and Keyword.get(opts, :discovery, :deferred) != :off

  defp judge_selected?(_module, _opts), do: false

  defp judge_available?({SystemOne, opts}), do: enabled_judge?(opts[:profile])
  defp judge_available?({TaskIntent, opts}), do: enabled_judge?(opts[:judge])

  defp judge_available?({_chat_judge, opts}) do
    model = opts[:model]

    key?("routing") and is_binary(model) and
      (match?({:ok, _}, Connections.target(model, "routing")) or
         match?({:ok, _}, ModelRoute.preview(model, "routing")))
  end

  defp enabled_judge?(name) when is_binary(name),
    do: match?({:ok, %{"enabled" => true}}, JudgeConfig.fetch(name))

  defp enabled_judge?(_missing), do: false

  ## Key configuration

  # What each feature runs on, as the overview's Configuration column shows
  # it. Managed rows never carry one: the host's endpoint names stay private.
  defp config(%{id: "labels"}) do
    backend = HTTP.config(:backend)
    if backend not in [nil, :off] and not blank?(HTTP.config(:model)), do: labeler(backend)
  end

  defp config(%{id: "sessions", state: state}) when state != :off,
    do: "Same model as labels"

  defp config(%{id: "categories", state: state}) when state != :off do
    policy = Settings.value!("extract.decisions")

    if is_map(policy) and policy["enabled"] == true and is_binary(policy["profile"]),
      do:
        "System One (#{policy["profile"]}), " <>
          coverage(DecisionConfig.scope(policy), List.wrap(policy["key_ids"])),
      else: "Same model as labels"
  end

  defp config(%{id: "ask"}) do
    case Enum.find(AskConfig.prerequisites(), &(&1.id == :model)) do
      %{model: model} when is_binary(model) and model != "" -> display_model(model)
      _none -> nil
    end
  end

  defp config(%{id: "fingerprints"}) do
    repo = Settings.value!("intel.model_repo")
    if Settings.value!("intel.embedder") == "serving" and not blank?(repo), do: repo
  end

  defp config(%{id: "routing"}) do
    case Enum.count(Ixway.Gateway.Registry.intents(), &judged?/1) do
      0 -> nil
      1 -> "1 profile with a judge"
      count -> "#{count} profiles with a judge"
    end
  end

  defp config(_row), do: nil

  defp judged?(%{strategy: {module, opts}}), do: judge_selected?(module, opts)
  defp judged?(_intent), do: false

  ## Rows

  defp ready(id, title, detail), do: row(id, title, :ready, detail, [])
  defp needs(id, title, detail, opts), do: row(id, title, :needs_setup, detail, opts)
  defp off(id, title, detail, opts), do: row(id, title, :off, detail, opts)

  defp row(id, title, state, detail, opts) do
    %{
      id: id,
      title: title,
      state: state,
      detail: detail,
      config: nil,
      fix: Keyword.get(opts, :fix),
      action: Keyword.get(opts, :action)
    }
  end

  defp fix(tab, anchor, label),
    do: %{path: "/configure/intelligence?tab=" <> tab <> "#" <> anchor, label: label}

  defp blank?(value), do: value in [nil, ""]

  @doc "Whether an active key holds `role`."
  @spec key?(role :: String.t()) :: boolean()
  def key?(role), do: match?({:ok, _key}, Keys.key_for_role(role))
end
