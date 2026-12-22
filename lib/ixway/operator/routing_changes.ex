defmodule Ixway.Operator.RoutingChanges do
  @moduledoc """
  Checked routing writes that a Configure page and a control-MCP plan share
  (ADR-0281 decision 5): putting or deleting a routing profile, and setting the default
  routing profile of the organization, a team, a person or a project.

  Gateway › Routing › Profiles (`IxwayWeb.Configure.RoutingProfileChange`)
  and Routing policy (`IxwayWeb.Configure.RoutingPolicyChange`) commit
  through `put_profile/4` and `set_policy_default/6`, and the plan
  operations `routing.profile.put` and `routing.policy.default` apply
  through the same functions. Each one:

  * re-checks the caller's current authority, assurance included, through
    `Ixway.Access.with_authority/4`;
  * fences on its own object, not on a whole document: a profile on its
    `Ixway.Operator.GatewayEditor.profile_revision/1` (`"absent"` for a new
    name), a default on the default and lock it was reviewed against. Edits
    elsewhere in the topology or the org model do not conflict;
  * validates as the editor does, and refuses in sentences.

  Review text lives here too (`profile_review/2`, `policy_review/1`), so a
  page's review entry and a plan's description read the same words.

  A profile change is logged in the setting history of `gateway.topology`; a
  project default in the project's change log (`Ixway.Execution`); a team,
  organization or person default in the configuration change log as subject
  type `"routing_policy"` (`Ixway.Org`). The source comes from
  `Ixway.Changes.source/1`, so a write made while a plan is applied is
  marked `"mcp"` and carries the plan id.
  """

  import Ecto.Query

  alias Ixway.{Access, Changes, Execution, Org, Repo}
  alias Ixway.Execution.Project
  alias Ixway.Gateway.Registry

  alias Ixway.Gateway.Routing.{
    CacheShadow,
    Capability,
    Catalog,
    Classifier,
    Declared,
    Economic,
    Escalation,
    External,
    Live,
    Pool,
    Stage,
    SystemOne,
    TaskIntent
  }

  alias Ixway.Operator.{
    Connections,
    GatewayChanges,
    GatewayEditor,
    ProviderLabel,
    Refusal,
    SubscriptionPools
  }

  alias Ixway.Org.{Principal, RoutingPolicy, Unit}
  alias Ixway.Org.RoutingPolicy.Tree
  alias Ixway.Routing.Readiness

  @absent "absent"

  @strategy_labels %{
    Declared => "Declared order",
    Stage => "Stage",
    Pool => "Pool",
    Live => "Live",
    Economic => "Economic",
    Capability => "Capability",
    CacheShadow => "Cache shadow",
    External => "External router",
    Classifier => "Classifier",
    Escalation => "Escalation",
    SystemOne => "System One",
    TaskIntent => "Task intent"
  }

  @policy_levels ~w(organization team person project)

  # ── Authority ──

  @doc "The action a scope must hold to write a routing profile (the topology's)."
  @spec authority(scope :: Ixway.Accounts.Scope.t() | nil) :: atom()
  def authority(scope), do: GatewayChanges.authority(scope)

  @doc """
  Whether the scope's role may write routing profiles, without the assurance
  a write needs. A control-MCP plan is checked with this at planning.
  """
  @spec permitted?(scope :: Ixway.Accounts.Scope.t() | nil) :: boolean()
  def permitted?(scope), do: GatewayChanges.permitted?(scope)

  @doc "Whether the scope's role may set routing policy defaults, without assurance."
  @spec policy_permitted?(scope :: Ixway.Accounts.Scope.t() | nil) :: boolean()
  def policy_permitted?(scope), do: Access.permitted_for?(scope, :configure_gateway, nil)

  # ── Profiles ──

  @doc "A profile that does not exist yet: Declared order, Shadow, pinned, Standard minimum."
  @spec blank_profile() :: map()
  def blank_profile,
    do: %{
      "name" => "",
      "capability" => "standard",
      "targets" => [],
      "strategy" => %{"module" => inspect(Declared), "opts" => %{}},
      "mode" => "shadow",
      "pin" => true,
      "residency" => "any",
      "requested_tier" => "floor",
      "placement" => "off",
      "local_first" => false
    }

  @doc "The profile named `name` in `document`, as the document spells it, or nil."
  @spec saved_profile(document :: map(), name :: String.t() | nil) :: map() | nil
  def saved_profile(_document, nil), do: nil

  def saved_profile(document, name),
    do: Enum.find(document["intents"] || [], &(&1["name"] == name))

  @doc """
  The fence a profile change is reviewed against: the profile's
  `GatewayEditor.profile_revision/1` in `document`, or `"absent"` when no
  profile has the name.
  """
  @spec profile_fence(document :: map(), name :: String.t()) :: String.t()
  def profile_fence(document, name),
    do: GatewayEditor.profile_revision(saved_profile(document, name)) || @absent

  @doc "The fence value for a profile name no profile has."
  @spec absent() :: String.t()
  def absent, do: @absent

  @doc "The shipped strategy module a document profile names, or nil."
  @spec strategy_module(profile :: map()) :: module() | nil
  def strategy_module(profile) do
    name = get_in(profile, ["strategy", "module"]) || inspect(Declared)
    Enum.find(Catalog.strategies(), &(inspect(&1) == name))
  end

  @doc "A strategy's name in the editor."
  @spec strategy_label(module :: module() | nil) :: String.t()
  def strategy_label(nil), do: "—"
  def strategy_label(module), do: Map.get(@strategy_labels, module, inspect(module))

  @doc """
  A strategy's short name, as a plan's arguments spell it: `declared`,
  `stage`, `cache_shadow`, `system_one`.
  """
  @spec strategy_name(module :: module()) :: String.t()
  def strategy_name(module),
    do: module |> Module.split() |> List.last() |> Macro.underscore()

  @doc "The strategy a short name (`strategy_name/1`) or module name names, or nil."
  @spec strategy_named(name :: String.t()) :: module() | nil
  def strategy_named(name) when is_binary(name) do
    Enum.find(Catalog.strategies(), &(strategy_name(&1) == name or inspect(&1) == name))
  end

  def strategy_named(_name), do: nil

  @doc """
  Checks putting `profile` into `document` exactly as `put_profile/4` would,
  without writing: the editor's own validation (names, targets, quality
  classes, location, strategy and options, fallbacks) and that each model the
  change adds is one its provider serves. `expected` is the profile's
  revision as reviewed, nil for a new one.
  """
  @spec check_profile(
          document :: map(),
          original :: String.t() | nil,
          profile :: map(),
          expected :: String.t() | nil
        ) :: :ok | {:error, term()}
  def check_profile(document, original, profile, expected) do
    with :ok <- pool_scope(profile),
         :ok <- served(document, original, profile),
         {:ok, _document} <-
           GatewayEditor.put_profile(document, change(original, profile, expected)) do
      :ok
    end
  end

  @doc """
  Writes routing profile `profile` (a whole intent object as the topology
  document spells it) as `scope`: replaces the profile named `original`, or
  adds it when `original` is nil.

  `expected` is the profile's `GatewayEditor.profile_revision/1` as it was
  reviewed (nil for a new profile); a profile that changed since is refused
  as `:stale_revision`, and a new name some profile took since is refused.
  The check runs under the topology lock, so a stale page and a stale plan
  are refused alike.
  """
  @spec put_profile(
          scope :: Ixway.Accounts.Scope.t() | nil,
          original :: String.t() | nil,
          profile :: map(),
          expected :: String.t() | nil
        ) :: {:ok, map()} | {:error, term()}
  def put_profile(scope, original, profile, expected) when is_map(profile) do
    Access.with_authority(scope, authority(scope), nil, fn ->
      with :ok <- pool_scope(profile) do
        Connections.put_profile(
          change(original, profile, expected),
          Changes.actor_id(scope),
          &served(&1, original, profile)
        )
      end
    end)
  end

  defp pool_scope(%{"subscription_pool" => %{} = pool}),
    do: SubscriptionPools.scope_exists(pool)

  defp pool_scope(_profile), do: :ok

  @doc """
  Deletes a profile at its reviewed revision, with current topology authority
  and assurance. Defaults must be reassigned first, including inactive organization rows;
  explicit allowlists stay unchanged and never become unrestricted.
  The authority lock serializes this check with checked policy writes.
  """
  @spec delete_profile(
          scope :: Ixway.Accounts.Scope.t() | nil,
          name :: String.t(),
          expected :: String.t()
        ) :: {:ok, map()} | {:error, term()}
  def delete_profile(scope, name, expected) when is_binary(name) do
    Access.with_authority(scope, authority(scope), nil, fn ->
      Connections.delete_profile(
        %{"name" => name, "expected" => expected},
        Changes.actor_id(scope),
        fn _document -> unused_default(name) end
      )
    end)
  end

  defp unused_default(name) do
    if in_experiment?(name),
      do: {:error, "This profile is used by an experiment. Stop it before deleting the profile."},
      else: default_unused(default_holders(name))
  end

  @doc "Whether an experiment that has not stopped routes through profile `name`."
  @spec in_experiment?(name :: String.t()) :: boolean()
  def in_experiment?(name) when is_binary(name),
    do:
      Repo.exists?(
        from c in Ixway.Routing.Intelligence.Campaign,
          where: c.intent == ^name and c.phase != "stopped"
      )

  defp default_unused([]), do: :ok

  defp default_unused(_holders),
    do:
      {:error,
       "This profile is still a routing default. Reassign or clear its defaults before deleting it."}

  @doc """
  Every row whose own default names profile `name`, labelled as
  `"Team Platform"`: organization and team units (inactive ones too),
  people, projects and active keys. `delete_profile/3` refuses while any
  remain.
  """
  @spec default_holders(name :: String.t()) :: [String.t()]
  def default_holders(name) when is_binary(name) do
    units =
      Repo.all(
        from u in Unit,
          where: u.default_intent == ^name,
          order_by: [u.kind != "org", u.name],
          select: {u.kind, u.name}
      )

    people =
      Repo.all(
        from p in Principal,
          where: p.default_intent == ^name,
          order_by: p.display_name,
          select: p.display_name
      )

    projects =
      Repo.all(
        from p in Project, where: p.default_intent == ^name, order_by: p.name, select: p.name
      )

    keys =
      Repo.all(
        from k in Ixway.Gateway.Key,
          where: k.status == "active" and k.default_intent == ^name,
          order_by: k.name,
          select: k.name
      )

    Enum.map(units, fn
      {"org", unit} -> "Organization #{unit}"
      {_kind, unit} -> "Team #{unit}"
    end) ++
      Enum.map(people, &"Person #{&1}") ++
      Enum.map(projects, &"Project #{&1}") ++
      Enum.map(keys, &"Key #{&1}")
  end

  defp change(original, profile, expected),
    do: %{"original" => original, "profile" => profile, "expected" => expected}

  # A model the change adds must be one its provider serves now. Models the
  # saved profile already lists are not re-checked: a model disabled since is
  # skipped by routing, and an unrelated edit should not be refused for it.
  defp served(document, original, profile) do
    kept = (saved_profile(document, original) || %{})["targets"] || []

    problems =
      for %{"backend" => backend, "model" => model} = target <- profile_targets(profile),
          target not in kept,
          match?(%{"enabled" => false}, GatewayChanges.model_state(document, backend, model)),
          do: "#{backend} / #{model}: its provider does not serve it; enable it first."

    case problems do
      [] -> SubscriptionPools.check_models(document, profile)
      problems -> {:error, Enum.join(["These models are not served:" | problems], "\n")}
    end
  end

  defp profile_targets(profile) do
    fallbacks = Map.values(profile["fallbacks"] || %{})
    Enum.uniq((profile["targets"] || []) ++ Enum.filter(fallbacks, &is_map/1))
  end

  @doc """
  The review of a profile change: a label, before and after text and its
  consequences, as the page's review entry and a plan's description show it.
  `saved` is the profile as stored (nil for a new one).
  """
  @spec profile_review(saved :: map() | nil, profile :: map()) :: %{
          label: String.t(),
          before: String.t(),
          after: String.t(),
          consequences: [String.t()]
        }
  def profile_review(saved, profile) do
    changes = profile_changes(saved, profile)

    {before, after_text} =
      if saved,
        do: {join(changes, :before), join(changes, :after)},
        else: {"new profile", summary(profile)}

    %{
      label: "Routing profile " <> (profile["name"] || "(unnamed)"),
      before: before,
      after: after_text,
      consequences: profile_consequences(saved, profile)
    }
  end

  @doc """
  Each field the draft changes, as `{label, before, after}` in the editor's
  own words.
  """
  @spec profile_changes(saved :: map() | nil, draft :: map()) ::
          [{String.t(), String.t(), String.t()}]
  def profile_changes(saved, draft) do
    saved = saved || %{}
    old_module = strategy_module(saved)
    new_module = strategy_module(draft)

    fields =
      [
        {"Strategy", strategy_label(old_module), strategy_label(new_module)},
        {"Mode", mode(saved["mode"]), mode(draft["mode"])},
        {"Minimum quality", class(saved["capability"]), class(draft["capability"])},
        {"Session pin", on_off(saved["pin"]), on_off(draft["pin"])},
        {"Location", location(saved), location(draft)},
        {"Replica placement", humanize(saved["placement"] || "off"),
         humanize(draft["placement"] || "off")},
        {"Requested tier", requested_tier(saved["requested_tier"]),
         requested_tier(draft["requested_tier"])},
        {"First-token target", latency(saved["latency"]), latency(draft["latency"])},
        {"Maximum cost", cost(saved["max_cost_per_mtok"]), cost(draft["max_cost_per_mtok"])},
        {"Display name", saved["display_name"] || "—", draft["display_name"] || "—"},
        {"Pool", pool_label(saved["subscription_pool"]), pool_label(draft["subscription_pool"])},
        {"Pool model access", pool_model_selection(saved), pool_model_selection(draft)}
      ] ++
        fallback_changes(saved, draft) ++
        option_changes(old_module, new_module, saved, draft) ++ target_changes(saved, draft)

    Enum.reject(fields, fn {_label, before, after_text} -> before == after_text end)
  end

  defp pool_label(nil), do: "Not a subscription pool"
  defp pool_label(pool), do: "#{pool["type"]} · #{pool["scope"]} #{pool["scope_id"]}"

  defp fallback_changes(saved, draft) do
    for {trigger, label} <- [
          {"safety", "Safety refusal fallback"},
          {"capacity", "Provider unavailable fallback"}
        ] do
      {label, fallback_label(get_in(saved, ["fallbacks", trigger])),
       fallback_label(get_in(draft, ["fallbacks", trigger]))}
    end
  end

  defp requested_tier("hint"), do: "Hint only"
  defp requested_tier(_floor), do: "Minimum"

  defp fallback_label(nil), do: "Off"
  defp fallback_label(target), do: target_label(target)

  defp option_changes(module, module, saved, draft) when not is_nil(module) do
    old = get_in(saved, ["strategy", "opts"]) || %{}
    new = get_in(draft, ["strategy", "opts"]) || %{}

    for %{key: key, label: label} <- Catalog.options(module),
        name = Atom.to_string(key),
        old[name] != new[name],
        do: {label, value(old[name]), value(new[name])}
  end

  defp option_changes(_old, _new, _saved, _draft), do: []

  defp target_changes(saved, draft) do
    old = Enum.map(saved["targets"] || [], &target_label/1)
    new = Enum.map(draft["targets"] || [], &target_label/1)

    cond do
      old == new ->
        []

      Enum.sort(old) == Enum.sort(new) ->
        [{"Models (in order)", "previous order", "new order"}]

      true ->
        added = Enum.map(new -- old, &("added " <> &1))
        removed = Enum.map(old -- new, &("removed " <> &1))
        [{"Models", "#{length(old)} models", Enum.join(added ++ removed, ", ")}]
    end
  end

  @doc "What a profile change does, in sentences the page and a plan share."
  @spec profile_consequences(saved :: map() | nil, draft :: map()) :: [String.t()]
  def profile_consequences(saved, draft) do
    saved = saved || %{}

    Enum.filter(
      [
        order_changed(saved, draft),
        enforcing(saved, draft),
        undecided(draft),
        judged(saved, draft),
        hinted(saved, draft),
        fallbacks_changed(saved, draft),
        pool_scope_changed(saved, draft),
        automatic_pool_models(saved, draft)
      ],
      &is_binary/1
    )
  end

  defp pool_model_selection(%{"subscription_pool" => %{"model_selection" => "all"}}),
    do: "All shared models, including new discoveries"

  defp pool_model_selection(_profile), do: "Selected models"

  defp automatic_pool_models(saved, draft) do
    if pool_model_selection(saved) != pool_model_selection(draft) and
         get_in(draft, ["subscription_pool", "model_selection"]) == "all",
       do:
         "This pool includes all model IDs available to every member, including future discoveries. Quality, key and project restrictions still apply."
  end

  defp pool_scope_changed(%{"subscription_pool" => pool}, %{"subscription_pool" => pool}), do: nil

  defp pool_scope_changed(_saved, %{"subscription_pool" => %{"scope" => "user"}}),
    do:
      "Only the named person's authenticated personal keys may discover or request this pool, within current key and project limits. Explicit sharing through other profiles remains available. This does not set a routing default."

  defp pool_scope_changed(%{"subscription_pool" => %{"scope" => "user"}}, _draft),
    do:
      "The personal-pool restriction is removed or shared. Other keys may reach these targets through authorized shared profiles or direct model routes; connections and reserves remain unchanged."

  defp pool_scope_changed(_saved, %{"subscription_pool" => %{}}),
    do:
      "Team and organization scope identify ownership; existing key and project access rules still apply. This does not set a routing default."

  defp pool_scope_changed(_saved, _draft), do: nil

  # What traffic moves: the declared order is what is sent in Shadow and
  # whenever the strategy declines, so a new first model moves those requests.
  defp order_changed(saved, draft) do
    old = saved["targets"] || []
    new = draft["targets"] || []

    case {List.first(old), List.first(new)} do
      {_first, nil} ->
        nil

      {same, same} ->
        removed = old -- new

        if removed != [],
          do: "Requests stop going to #{Enum.map_join(removed, ", ", &target_label/1)}."

      {_old_first, first} ->
        "In Shadow, and whenever the strategy declines, requests this profile serves go to " <>
          "#{target_label(first)} first."
    end
  end

  defp fallbacks_changed(saved, draft) do
    if (saved["fallbacks"] || %{}) != (draft["fallbacks"] || %{}) and
         (draft["fallbacks"] || %{}) != %{} do
      "Fallback models are reserved for their trigger, even in Shadow. The original request may be sent to another provider; refused generations may still be charged, with combined costs unallocated."
    end
  end

  defp enforcing(%{"mode" => "enforce"}, _draft), do: nil

  defp enforcing(_saved, %{"mode" => "enforce"}),
    do: "Enforced: requests go where the strategy sends them."

  defp enforcing(_saved, _draft), do: nil

  defp undecided(%{"mode" => "enforce"} = draft) do
    module = strategy_module(draft)

    case module && Readiness.check(module, get_in(draft, ["strategy", "opts"]) || %{}, draft) do
      %{status: :cannot_decide, reasons: [reason | _]} ->
        "#{strategy_label(module)} needs setup: #{reason.text} " <>
          "Enforced, this profile decides nothing until it can."

      _other ->
        nil
    end
  end

  defp undecided(_draft), do: nil

  defp judged(saved, draft) do
    if strategy_module(draft) == SystemOne and strategy_module(saved) != SystemOne,
      do:
        "System One authorizes paid background judgments of this profile's sessions, " <>
          "including in Shadow."
  end

  defp hinted(%{"requested_tier" => "hint"}, _draft), do: nil

  defp hinted(_saved, %{"requested_tier" => "hint"}),
    do: "A hint lets the strategy route below the model a client asked for."

  defp hinted(_saved, _draft), do: nil

  @doc """
  Who reaches profile `name` now, in sentences counted from the policy tree
  (`Ixway.Org.RoutingPolicy.Tree.reach/2`): keys whose default it is, levels
  and people that name it, and keys that may name it themselves.
  """
  @spec profile_reach(name :: String.t(), rows :: [map()] | nil) :: [String.t()]
  def profile_reach(name, rows \\ nil) do
    reach = Tree.reach(rows || Tree.rows(), name)
    levels = reach.levels ++ reach.people

    [
      "Active keys that get #{name} as their default for a plain model name now: " <>
        "#{length(reach.keys)}.",
      if(levels != [],
        do: "It is the default set on " <> Enum.map_join(levels, ", ", &level_text/1) <> "."
      ),
      "Active keys that may name #{name} as their model: #{reach.nameable}."
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp level_text(%{kind: kind, name: name}), do: "#{level_label(Atom.to_string(kind))} #{name}"

  @doc """
  A profile as one line: strategy, mode, session pin, minimum quality, its
  models in order and its fallbacks. A plan's before and after use it.
  """
  @spec profile_text(profile :: map() | nil) :: String.t()
  def profile_text(nil), do: "—"

  def profile_text(profile) do
    fallbacks =
      for {trigger, label} <- [{"safety", "safety"}, {"capacity", "unavailable"}],
          target = get_in(profile, ["fallbacks", trigger]),
          do: "#{label} → #{target_label(target)}"

    [
      strategy_label(strategy_module(profile)),
      mode(profile["mode"]),
      if(profile["display_name"], do: "name " <> profile["display_name"]),
      "pin " <> on_off(profile["pin"]),
      "minimum " <> class(profile["capability"]),
      "models: " <> targets_text(profile["targets"]),
      if(profile["subscription_pool"], do: "pool " <> pool_label(profile["subscription_pool"])),
      if(fallbacks != [], do: "fallbacks: " <> Enum.join(fallbacks, ", "))
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" · ")
  end

  defp targets_text([_ | _] = targets),
    do:
      targets
      |> Enum.with_index(1)
      |> Enum.map_join(", ", fn {t, i} -> "#{i}. #{target_label(t)}" end)

  defp targets_text(_none), do: "none"

  defp summary(profile) do
    count = length(profile["targets"] || [])

    Enum.join(
      [
        strategy_label(strategy_module(profile)),
        mode(profile["mode"]),
        "#{count} #{if count == 1, do: "model", else: "models"}"
      ],
      " · "
    )
  end

  defp join([], _side), do: "unchanged"

  defp join(changes, :before),
    do: Enum.map_join(changes, " · ", fn {label, before, _after} -> "#{label} #{before}" end)

  defp join(changes, :after),
    do:
      Enum.map_join(changes, " · ", fn {label, _before, after_text} ->
        "#{label} #{after_text}"
      end)

  @doc "A profile target as a person reads it: provider name / model."
  @spec target_label(target :: map()) :: String.t()
  def target_label(%{"backend" => backend, "model" => model}),
    do: "#{ProviderLabel.text(backend)} / #{model}"

  defp mode("enforce"), do: "Enforced"
  defp mode(_shadow), do: "Shadow"

  defp class(nil), do: "—"
  defp class(value), do: String.capitalize(to_string(value))

  defp on_off(value) when value in [false, "false"], do: "off"
  defp on_off(_on), do: "on"

  defp location(%{"residency" => "local_only"}), do: "Local only"
  defp location(%{"local_first" => true}), do: "Prefer local"
  defp location(_any), do: "Any"

  defp latency(nil), do: "none"
  defp latency("interactive"), do: "Interactive"
  defp latency("batch"), do: "Batch"
  defp latency(ms), do: "#{ms} ms"

  defp cost(nil), do: "no limit"
  defp cost(value), do: "$#{value} per million tokens"

  defp value(nil), do: "default"
  # A task list is the one option that is not a scalar: name its tasks.
  defp value(tasks) when is_list(tasks), do: Enum.map_join(tasks, ", ", &task_name/1)
  defp value(value), do: to_string(value)

  defp task_name(%{"name" => name}) when is_binary(name), do: name
  defp task_name(_task), do: "?"

  defp humanize(value),
    do: value |> to_string() |> String.replace("_", " ") |> String.capitalize()

  # ── Routing policy defaults ──

  @typedoc "A level's default and lock, as reviewed: the fence of a default change."
  @type policy_state :: %{default: String.t() | nil, locked: boolean()}

  @doc "The levels a default can be set on."
  @spec policy_levels() :: [String.t()]
  def policy_levels, do: @policy_levels

  @doc "A level's name as the page writes it."
  @spec level_label(level :: String.t()) :: String.t()
  def level_label("organization"), do: "Organization"
  def level_label("project"), do: "Project"
  def level_label("team"), do: "Unit"
  def level_label("person"), do: "Person"
  def level_label("key"), do: "Key"

  @doc """
  The row a level's default lives on: the organization unit, a team (a
  unit), a person (a principal) or a project. `{:error, :not_found}` for no
  such row, and for an organization id that is not the root.
  """
  @spec policy_row(level :: String.t(), id :: String.t()) ::
          {:ok, Unit.t() | Principal.t() | Project.t()} | {:error, :not_found}
  def policy_row(level, id) when level in @policy_levels, do: fetch_row(level, id, false)
  def policy_row(_level, _id), do: {:error, :not_found}

  @organization_name "Organization"

  @doc """
  The organization level as it stands: `{:ok, unit}` for the default
  project's single tree root, `:absent` when the default project has no team
  tree at all (a fresh install), and `:forest` when its tree has several
  roots, so no unit is the organization (`Ixway.Org.RoutingPolicy.organization_unit/0`).
  """
  @spec organization() :: {:ok, Unit.t()} | :absent | :forest
  def organization do
    case RoutingPolicy.organization_unit() do
      %Unit{} = unit ->
        {:ok, unit}

      nil ->
        default = Project.default_id()

        if Repo.exists?(from(u in Unit, where: u.project_id == ^default)),
          do: :forest,
          else: :absent
    end
  end

  @doc "The name `create_organization/1` gives the organization root it creates."
  @spec organization_root_name() :: String.t()
  def organization_root_name, do: @organization_name

  @doc """
  What creating the organization root means, as a sentence for a review.
  """
  @spec organization_creation() :: String.t()
  def organization_creation,
    do:
      "Creates the organization root, #{@organization_name}, at the top of the default " <>
        "project's unit tree, which has no units yet. It holds no unit or person, so its " <>
        "default reaches no key until people are placed in units under it " <>
        "(Settings › Organization); a key bound to nobody reaches only its project's default."

  @doc """
  Creates the organization root on an installation whose default project has
  no team tree yet (`organization/0` is `:absent`), as `scope`: a root unit
  of kind `org` named `organization_root_name/0`, through `Ixway.Org.create_unit/2`
  (which authorizes `project_configure` for the default project). It needs
  `configure_gateway` with assurance, like a default change, and records a
  `"routing_policy"` change. It is refused once any unit exists in the default
  project, so it never turns a tree into a forest.
  """
  @spec create_organization(scope :: Ixway.Accounts.Scope.t() | nil) ::
          {:ok, Unit.t()} | {:error, term()}
  def create_organization(scope) do
    Access.with_authority(scope, :configure_gateway, nil, fn ->
      case organization() do
        :absent ->
          insert_organization(scope)

        _exists ->
          {:error,
           "The organization's unit tree changed since this was reviewed. Review it again."}
      end
    end)
  end

  defp insert_organization(scope) do
    attrs = %{project_id: Project.default_id(), kind: "org", name: @organization_name}

    with {:ok, unit} <- Org.create_unit(scope, attrs) do
      Changes.record!(
        %{
          subject_type: "routing_policy",
          subject_id: unit.id,
          project_id: unit.project_id,
          action: "created",
          after: %{"level" => "organization", "name" => unit.name},
          source: "browser"
        },
        Changes.actor_id(scope)
      )

      {:ok, unit}
    end
  end

  @doc "A row's default and lock as they are now (`t:policy_state/0`)."
  @spec policy_state(level :: String.t(), row :: struct()) :: policy_state()
  def policy_state("project", %Project{} = project),
    do: %{default: blank(project.default_intent), locked: false}

  def policy_state(_level, row) do
    default = blank(row.default_intent)
    %{default: default, locked: default != nil and row.default_intent_override == true}
  end

  @doc "A row's name as the page writes it."
  @spec policy_name(level :: String.t(), row :: struct()) :: String.t()
  def policy_name("project", project), do: project.name
  def policy_name("person", principal), do: principal.display_name
  def policy_name(_unit, unit), do: unit.name

  @doc "A level's lock as it would be stored: only a default above a project can be locked."
  @spec effective_lock(level :: String.t(), default :: String.t() | nil, locked :: boolean()) ::
          boolean()
  def effective_lock(level, default, locked),
    do: level != "project" and locked == true and default != nil

  @doc """
  Whether `name` is a profile the level's keys could use: an organization
  profile in `document` or the served registry, or a profile the row's own
  project built. Clearing a default (nil) is always allowed. `document` is
  the topology the change is checked against: the stored one, or a plan's
  topology after its earlier operations.
  """
  @spec profile_usable(
          name :: String.t() | nil,
          project_id :: Ecto.UUID.t() | nil,
          document :: map()
        ) ::
          :ok | {:error, String.t()}
  def profile_usable(nil, _project_id, _document), do: :ok

  def profile_usable(name, project_id, document) do
    cond do
      saved_profile(document, name) ->
        :ok

      Registry.intent(name) != :error ->
        if Registry.intent_owner(name) in [nil, project_id],
          do: :ok,
          else: {:error, "#{name} belongs to another project."}

      true ->
        {:error, "No routing profile is named #{name}."}
    end
  end

  @doc "The project a level's row belongs to."
  @spec policy_project(level :: String.t(), row :: struct()) :: Ecto.UUID.t()
  def policy_project("project", %Project{id: id}), do: id
  def policy_project(_level, row), do: row.project_id

  @doc """
  Sets the default routing profile of one level as `scope`: the
  organization's, a team's, a person's or a project's. `default` is a
  profile name, or nil to inherit; `opts[:locked]` enforces it on everyone
  below (not for a project).

  `expected` is the row's `t:policy_state/0` as reviewed (atom or string
  keys); a row changed since is refused. A profile the level's keys could
  not use is refused. The row is locked for the check and the write. A
  project default writes through `Ixway.Execution.update_project_default/4`,
  the others through `Ixway.Org.update_unit/3` and `update_principal/3`,
  which authorize `project_configure` for the row's project and log the
  change.
  """
  @spec set_policy_default(
          scope :: Ixway.Accounts.Scope.t() | nil,
          level :: String.t(),
          id :: String.t(),
          default :: String.t() | nil,
          expected :: map(),
          opts :: keyword()
        ) :: {:ok, struct()} | {:error, term()}
  def set_policy_default(scope, level, id, default, expected, opts \\ [])

  def set_policy_default(scope, level, id, default, expected, opts)
      when level in @policy_levels do
    locked = effective_lock(level, default, Keyword.get(opts, :locked, false))

    Access.with_authority(scope, :configure_gateway, nil, fn ->
      with {:ok, row} <- fetch_row(level, id, true),
           :ok <- fresh(level, row, expected),
           :ok <-
             profile_usable(default, policy_project(level, row), Connections.stored_document()) do
        write(scope, level, row, default, locked)
      else
        {:error, :not_found} -> {:error, "That #{level_label(level)} no longer exists."}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  def set_policy_default(_scope, _level, _id, _default, _expected, _opts),
    do: {:error, "Choose the organization, a project, a unit or a person."}

  defp write(scope, "project", %Project{} = project, default, _locked),
    do: Execution.update_project_default(scope, project.id, default, project.revision)

  defp write(scope, "person", %Principal{} = principal, default, locked),
    do: Org.update_principal(scope, principal.id, attrs(default, locked))

  defp write(scope, _unit, %Unit{} = unit, default, locked),
    do: Org.update_unit(scope, unit.id, attrs(default, locked))

  defp attrs(default, locked), do: %{default_intent: default, default_intent_override: locked}

  # Reviewed against one default and lock; another writer since makes this a
  # change to something the reviewer never saw.
  defp fresh(level, row, expected) do
    if policy_state(level, row) == state(expected),
      do: :ok,
      else:
        {:error,
         "This default changed since you staged it or a plan described it. Review it again."}
  end

  defp state(%{default: default, locked: locked}), do: %{default: default, locked: locked}

  defp state(%{"default" => default, "locked" => locked}),
    do: %{default: default, locked: locked}

  defp state(_other), do: nil

  defp fetch_row(level, id, lock?) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{} = row <- get(schema(level), uuid, lock?),
         true <- level != "organization" or organization?(row) do
      {:ok, row}
    else
      _invalid_missing_or_wrong_level -> {:error, :not_found}
    end
  end

  defp get(schema, id, false), do: Repo.get(schema, id)

  defp get(schema, id, true),
    do: Repo.one(from(r in schema, where: r.id == ^id, lock: "FOR UPDATE"))

  defp organization?(%Unit{} = unit) do
    case RoutingPolicy.organization_unit() do
      %Unit{id: id} -> id == unit.id
      nil -> false
    end
  end

  defp schema("project"), do: Project
  defp schema("person"), do: Principal
  defp schema(_unit), do: Unit

  @doc """
  The review of a default change: before and after text and its
  consequences. `change` carries `level`, `name`, `default`, `locked` and
  `before` (`t:policy_state/0`).
  """
  @spec policy_review(change :: map()) :: %{
          label: String.t(),
          before: String.t(),
          after: String.t(),
          consequences: [String.t()]
        }
  def policy_review(%{level: level, name: name, before: before} = change) do
    %{
      label: "Default routing profile · #{level_label(level)} #{name}",
      before: policy_text(before),
      after: policy_text(change),
      consequences: policy_consequences(change)
    }
  end

  @doc ~s(A default and lock as text: "inherits", the name, or "name · locked".)
  @spec policy_text(state :: map()) :: String.t()
  def policy_text(%{default: nil}), do: "inherits"
  def policy_text(%{default: default, locked: true}), do: "#{default} · locked"
  def policy_text(%{default: default}), do: default

  @doc """
  What a default change does, in sentences the page and a plan share: who
  inherits it under the descent (`docs/configure/routing-policy.md`) and what
  a lock changes.
  """
  @spec policy_consequences(change :: map()) :: [String.t()]
  def policy_consequences(%{level: level, default: default, before: before} = change) do
    locked = Map.get(change, :locked, false)

    [inherits(level, default, before), lock_change(locked, before.locked)]
    |> Enum.filter(&is_binary/1)
  end

  defp inherits(_level, same, %{default: same}), do: nil

  defp inherits(_level, nil, _before),
    do:
      "Keys that took their default here inherit from the next level up, or get the model " <>
        "the client asked for when none sets one."

  defp inherits("organization", default, _before),
    do:
      "Keys bound to a person in the organization's unit tree that have no nearer default " <>
        "get #{default} for a plain model name; a key bound to nobody reaches only its project's default."

  defp inherits("project", default, _before),
    do:
      "Keys in this project with no key, person or unit default of their own get #{default} " <>
        "for a plain model name. A project default cannot be enforced."

  defp inherits("team", default, _before),
    do:
      "People whose primary unit is this one, or a unit beneath it, get #{default} for a plain " <>
        "model name unless their key, they or a nearer unit set a default."

  defp inherits("person", default, _before),
    do:
      "Keys bound to this person that have no default of their own get #{default} for a plain " <>
        "model name."

  defp lock_change(true, false),
    do: "Locked: it beats every default below it, keys' own included."

  defp lock_change(false, true), do: "Unlocked: nearer defaults, and keys' own, win again."
  defp lock_change(_locked, _was), do: nil

  @doc """
  How many active keys sit beneath a level in the policy tree, and how many
  take their default from it now, as a sentence.
  """
  @spec policy_reach(level :: String.t(), id :: String.t(), rows :: [map()] | nil) :: String.t()
  def policy_reach(level, id, rows \\ nil) do
    rows = rows || Tree.rows()
    kind = String.to_existing_atom(level)

    case Enum.split_while(rows, &(not (&1.kind == kind and &1.id == id))) do
      {_before, [row | rest]} ->
        keys =
          rest
          |> Enum.take_while(&(&1.depth > row.depth))
          |> Enum.filter(&(&1.kind == :key))

        from_here = Enum.count(keys, &(&1.set_by == id))

        "Active keys beneath it: #{length(keys)}; of those, #{from_here} take their " <>
          "default from it now."

      {_rows, []} ->
        "Active keys beneath it: 0."
    end
  end

  @doc "A refused routing write as a sentence."
  @spec refusal(reason :: term()) :: String.t()
  def refusal(reason), do: Refusal.sentence(reason)

  defp blank(nil), do: nil

  defp blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end
end
