defmodule Ixway.Gateway.Registry do
  @moduledoc """
  Owns the effective gateway topology — backends, aliases, intents, mappings
  and the declared counterfactual baseline — and the per-node routing state
  kept beside it: cooldowns, credential cursors, once-per-node log markers.

  ## The topology is one persistent term

  Loaded before the endpoint starts from the layered gateway topology, fully
  validated, then published as a single `:persistent_term` with every
  per-request derivation already made: backends normalized, the
  priority-ordered backend list, a model → serving-backends index, and the
  sorted alias, intent and mapping lists. The new topology replaces the old
  in one `:persistent_term.put/2`, so a proxied request observes neither an
  empty registry nor a half-applied UI edit.

  A read is a pointer into the literal area and copies nothing. The topology
  used to be one ETS row, and `:ets.lookup/2` copies a row into the caller's
  heap — so every `backend/1`, `intent/1` or `config/0` copied the whole
  topology, provider catalogues included (a backend that declares no models
  serves its provider's catalogue: hundreds of ids for OpenAI, more for
  OpenRouter). A proxied request makes 13 to 30 of those reads, and each cost
  from a few microseconds on a toy topology to ~90µs at ~470KB, so routing
  cost grew with the catalogue rather than with the request.

  The price moves to the write side. Replacing a persistent term starts a
  global GC: every process on the node scans its heap for references into the
  old term, and copies any it still holds. That is acceptable because
  publishing happens at boot, on `reload/0` — a topology save, here or on a
  peer — and through the test seams, never per request; and a `put/2` of a
  term equal to the one already published is a no-op in the runtime, so a
  reload that changed nothing costs nothing. Anything that ever republishes on
  a timer must keep that property: the derivation below is deterministic, and
  must stay free of references, pids and freshly compiled regexes, which
  would make every reload look like a change.

  Backends are normalized once, as they are published, so no read normalizes.
  A dev hot reload that changes `Ixway.Gateway.Backend`'s field set therefore
  reaches the published structs at the next `reload/0`, not the next read;
  `Backend`'s accessors take a stale struct-shaped map in the meantime.

  Until the registry has published — it starts early in the tree, but a read
  can come from tooling that never starts it — reads fall back to a topology
  built from `Application.get_env/3` with no backends, aliases or intents.

  ## Routing state stays in ETS

  Cooldowns, credential cursors and log markers are *written* on the request
  path, which a persistent term must never be, so each has an ETS table owned
  by this process, write-concurrent. Credential cursors get their own: they
  are bumped once per request to a pooled backend, and used to share the
  topology's table, where every bump took the table lock that readers copying
  the whole topology waited behind. Cooldowns and cursors reset on `reload/0`.
  """

  use GenServer

  require Logger

  alias Ixway.Gateway.SubscriptionPool

  alias Ixway.Gateway.{
    Backend,
    Baseline,
    Capability,
    Dispatch,
    FleetConfig,
    FleetDepth,
    InFlight,
    Intent,
    ModelAlias,
    Policy
  }

  alias Ixway.Gateway.Routing.{Classifier, Escalation, PlanCache}
  alias Ixway.Intelligence.Connections
  alias Ixway.Operator.GatewayConfig

  @topology {__MODULE__, :topology}
  @cooldowns :ixway_gateway_cooldowns
  @cursors :ixway_gateway_credential_cursors
  @warnings :ixway_gateway_warnings
  @catalog_dialects [:anthropic, :openai_chat, :responses]
  @transition_retry_ms 100

  @typedoc """
  The published topology. The first group is loaded from configuration; the
  second is derived from the first on every publish and never set on its own.
  """
  @type snapshot :: %{
          optional(:retained_engine_origins) => map(),
          optional(:dispatch_backends) => %{optional(String.t()) => Backend.t()},
          config: keyword(),
          backends: %{optional(String.t()) => Backend.t()},
          batch_providers: MapSet.t(String.t()),
          subscription_owners: %{optional(String.t()) => map()},
          pool_target_policies: %{optional({String.t(), String.t()}) => map()},
          aliases: %{optional(String.t()) => ModelAlias.t()},
          intents: %{optional(String.t()) => Intent.t()},
          declared_intents: %{optional(String.t()) => Intent.t()},
          project_intents: %{optional(String.t()) => map()},
          intent_owners: %{optional(String.t()) => Ecto.UUID.t()},
          catalog_defaults: %{optional(atom()) => String.t()},
          intent_mappings: %{optional(String.t()) => map()},
          baseline: map() | nil,
          rejected_backends: [%{id: String.t(), reason: String.t()}],
          backend_list: [Backend.t()],
          serving: %{optional(String.t()) => [String.t()]},
          resource_members: %{optional(String.t()) => [String.t()]},
          retained_resource_members: %{optional(String.t()) => [String.t()]},
          resource_cost_models: %{optional(String.t()) => map()},
          pending_resource_transitions: [map()],
          alias_list: [ModelAlias.t()],
          intent_list: [Intent.t()],
          mapping_list: [map()]
        }

  ## Client API

  @doc "Validates and publishes the initial topology and owns the node's routing state."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Atomically replaces the registry from the effective layered topology."
  @spec reload() :: :ok
  def reload, do: GenServer.call(__MODULE__, :reload)

  @doc "Republish catalogue-dependent routing decisions while preserving connection cooldowns."
  @spec refresh_catalogue() :: :ok
  def refresh_catalogue, do: GenServer.call(__MODULE__, :refresh_catalogue, :infinity)

  @doc "Looks up a backend by ID, excluding private intelligence connections."
  @spec backend(id :: String.t()) :: {:ok, Backend.t()} | :error
  def backend(id) do
    if Connections.private?(id), do: :error, else: dispatch_backend(id)
  end

  @doc "A backend selected by the router, including a purpose-authorized internal destination."
  @spec dispatch_backend(String.t()) :: {:ok, Backend.t()} | :error
  def dispatch_backend(id) do
    Map.fetch(dispatch_backends(current()), id)
  end

  defp dispatch_backends(%{dispatch_backends: backends}), do: backends
  defp dispatch_backends(%{backends: backends}), do: backends

  @doc false
  @spec intelligence_target(String.t()) :: {:ok, map()} | :error
  def intelligence_target(selector),
    do: Map.fetch(Map.get(current(), :intelligence_targets, %{}), selector)

  @doc false
  @spec intelligence_judge?(String.t()) :: boolean()
  def intelligence_judge?(selector),
    do: MapSet.member?(Map.get(current(), :intelligence_judges, MapSet.new()), selector)

  @doc "Connection ownership, independent of pool memberships. Published with the topology."
  @spec subscription_owner(id :: String.t()) :: map() | nil
  def subscription_owner(id), do: Map.get(Map.get(current(), :subscription_owners, %{}), id)

  @doc "Personal target owners and explicit shared profiles, derived with the atomic topology."
  @spec pool_target_policy(target :: map()) :: map() | nil
  def pool_target_policy(%{backend: backend, model: model}),
    do: Map.get(Map.get(current(), :pool_target_policies, %{}), {backend, model})

  @doc "Whether this topology contains a direct provider with a supported Batch API."
  @spec batch_provider_available?() :: boolean()
  def batch_provider_available?,
    do: MapSet.size(Map.get(current(), :batch_providers, MapSet.new())) > 0

  @doc "Whether this backend has a direct connection to a batch provider in the published topology."
  @spec batch_provider?(id :: String.t()) :: boolean()
  def batch_provider?(id),
    do: MapSet.member?(Map.get(current(), :batch_providers, MapSet.new()), id)

  @doc "Every backend, ordered by priority and then id."
  @spec backends() :: [Backend.t()]
  def backends, do: current().backend_list

  @doc """
  Resource membership derived off path. Removed endpoint IDs remain indexed while
  local, fresh peer or reserved work can occupy their old domain; they remain
  absent from serving authority. One background retry prunes retired membership.
  """
  @spec resource_members(String.t()) :: [String.t()] | :unknown
  def resource_members(key) do
    topology = current()

    case Map.get(topology, :resource_members) do
      %{} = members ->
        Map.get(members, key, :unknown)

      _old_snapshot ->
        legacy_resource_member(topology.backends, key)
    end
  end

  @doc "The current declared resource hardware budget, independent of retained member counts."
  @spec resource_cost_model(String.t()) :: map() | nil
  def resource_cost_model(key), do: Map.get(Map.get(current(), :resource_cost_models, %{}), key)

  @doc "Resource moves waiting for old local work to finish on this gateway."
  @spec pending_resource_transitions() :: [map()]
  def pending_resource_transitions, do: Map.get(current(), :pending_resource_transitions, [])

  defp legacy_resource_member(backends, key) do
    case backends do
      %{^key => backend} ->
        if is_nil(Map.get(backend, :resource_group)), do: [key], else: :unknown

      _missing ->
        :unknown
    end
  end

  @doc """
  The backends that serve `model`, in `backends/0` order.

  Exactly `Enum.filter(backends(), &Backend.serves?(&1, model))`, answered
  from an index built at publish, so a request that routes a bare model id
  does not test every backend's served set to find the few that hold it.
  """
  @spec backends_serving(model :: String.t()) :: [Backend.t()]
  def backends_serving(model) when is_binary(model) do
    %{serving: serving} = snapshot = current()
    backends = dispatch_backends(snapshot)

    case serving do
      %{^model => ids} -> Enum.map(ids, &Map.fetch!(backends, &1))
      _unserved -> []
    end
  end

  @doc "The complete effective gateway configuration held with the routing snapshot."
  @spec config() :: keyword()
  def config, do: current().config

  @doc "Lists the model aliases in the current routing snapshot."
  @spec aliases() :: [ModelAlias.t()]
  def aliases, do: current().alias_list

  @doc "Looks up a declared model alias by name."
  @spec model_alias(name :: String.t()) :: {:ok, ModelAlias.t()} | :error
  def model_alias(name) do
    case current().aliases do
      %{^name => model_alias} -> {:ok, model_alias}
      _missing -> :error
    end
  end

  @doc "Lists the current routing intents before caller-specific access checks."
  @spec intents() :: [Intent.t()]
  def intents, do: current().intent_list

  @doc "The one explicitly configured recommended routing abstraction per ingress dialect."
  @spec catalog_defaults() :: %{optional(atom()) => String.t()}
  def catalog_defaults, do: current().catalog_defaults

  @doc "Looks up an intent by name without applying a project filter."
  @spec intent(name :: String.t()) :: {:ok, Intent.t()} | :error
  def intent(name) do
    case current().intents do
      %{^name => intent} -> {:ok, intent}
      _missing -> :error
    end
  end

  @doc """
  `intent/1` as one project's key sees it (ADR-0250 decision 3): a profile a
  project built is that project's alone, so to a key in any other project its
  name is no profile at all and passes through like any model name.
  """
  @spec intent_for(name :: String.t(), project_id :: Ecto.UUID.t() | nil) ::
          {:ok, Intent.t()} | :error
  def intent_for(name, project_id) do
    topology = current()

    with %{^name => intent} <- topology.intents,
         owner when owner in [nil, project_id] <- intent_owner(topology, name) do
      {:ok, intent}
    else
      _missing_or_another_projects -> :error
    end
  end

  @doc "The project that built a profile, or nil for an organization profile."
  @spec intent_owner(name :: String.t()) :: Ecto.UUID.t() | nil
  def intent_owner(name), do: intent_owner(current(), name)

  defp intent_owner(topology, name), do: Map.get(Map.get(topology, :intent_owners, %{}), name)

  @doc "Every project-built profile's name and the project that built it."
  @spec intent_owners() :: %{optional(String.t()) => Ecto.UUID.t()}
  def intent_owners, do: Map.get(current(), :intent_owners, %{})

  @doc """
  Installs the project-built profiles `Ixway.Execution.ProjectProfiles`
  projected, as `%{name => %{intent: Intent.t(), project_id: id}}`.

  Published beside the topology's own intents and kept across `reload/0`. A
  topology intent or alias of the same name wins, so a project can never
  shadow an organization route. An unchanged set publishes nothing.
  """
  @spec put_project_intents(%{optional(String.t()) => map()}) :: :ok
  def put_project_intents(intents) when is_map(intents) do
    if Map.get(current(), :project_intents, %{}) == intents,
      do: :ok,
      else: update(&Map.put(&1, :project_intents, intents))
  end

  @doc """
  Resolves an explicit model pattern only when the key consented to that mapping id.

  Mappings are tried in id order and the first consented one whose pattern
  matches wins. The mapping and the intent it names come from one snapshot.
  """
  @spec mapped_intent(model :: String.t(), consented_ids :: [String.t()]) ::
          {:ok, Intent.t(), map()} | :error
  def mapped_intent(model, consented_ids) when is_binary(model) and is_list(consented_ids) do
    %{mapping_list: mappings, intents: intents} = current()

    with %{} = mapping <-
           Enum.find(mappings, &(&1.id in consented_ids and pattern_match?(&1.pattern, model))),
         {:ok, intent} <- Map.fetch(intents, mapping.intent) do
      {:ok, intent, mapping}
    else
      _ -> :error
    end
  end

  @doc "The declared counterfactual baseline, or nil when none is configured."
  @spec baseline() :: map() | nil
  def baseline, do: current().baseline

  @doc false
  @spec next_credential_slot(backend_id :: String.t(), total_weight :: pos_integer()) ::
          pos_integer()
  def next_credential_slot(backend_id, total_weight) do
    :ets.update_counter(@cursors, backend_id, {2, 1, total_weight, 1}, {backend_id, 0})
  end

  @doc "Puts a backend on cooldown for `ms` milliseconds (pre-first-byte failures only)."
  @spec cooldown(backend_id :: String.t(), ms :: pos_integer()) :: :ok
  def cooldown(backend_id, ms) do
    until = System.monotonic_time(:millisecond) + ms
    :ets.insert(@cooldowns, {backend_id, until})
    :ok
  end

  @doc "Returns true while this node's cooldown for the backend is still in force."
  @spec cooled_down?(backend_id :: String.t()) :: boolean()
  def cooled_down?(backend_id) do
    case :ets.lookup(@cooldowns, backend_id) do
      [{_, until}] -> System.monotonic_time(:millisecond) < until
      [] -> false
    end
  end

  @doc "Milliseconds until a backend's cooldown lifts; 0 when it is not cooling down."
  @spec cooldown_remaining_ms(backend_id :: String.t()) :: non_neg_integer()
  def cooldown_remaining_ms(backend_id) do
    case :ets.lookup(@cooldowns, backend_id) do
      [{_, until}] -> max(until - System.monotonic_time(:millisecond), 0)
      [] -> 0
    end
  end

  @doc """
  Claims a once-per-node log marker, returning `true` for the first caller only.

  For the hot-path warnings an operator's own configuration can provoke — a
  `default_intent` naming nothing, and its kind — where the alternative is a
  line repeated on every request until someone fixes the typo.

  `:ets.insert_new/2`, deliberately, and never `:persistent_term.put/2`: a
  persistent-term write scans every process on the node for references to the
  term it replaces, so a marker keyed on anything a client or an admin field
  can vary turns one misconfiguration into a global pause per distinct value.
  Marker terms must stay bounded — key them on the configured string, not on
  the key or session that happened to send it.
  """
  @spec warn_once?(marker :: term()) :: boolean()
  def warn_once?(marker), do: :ets.insert_new(@warnings, {marker})

  ## Test seams
  #
  # Each publishes through the path a reload takes — derived, normalized, one
  # `put/2` — serialized with reloads through this process, and lasts until
  # the next `reload/0`. Nothing in the running system calls them.

  @doc false
  @spec snapshot() :: snapshot()
  def snapshot, do: current()

  @doc false
  @spec restore(snapshot :: snapshot()) :: :ok
  def restore(%{} = snapshot), do: update(fn _current -> snapshot end)

  @doc false
  @spec put_backend(backend :: Backend.compatible()) :: :ok
  def put_backend(%{} = backend) do
    backend = Backend.normalize(backend)
    update(&put_in(&1, [:backends, Backend.id(backend)], backend))
  end

  @doc false
  @spec delete_backend(id :: String.t()) :: :ok
  def delete_backend(id), do: update(&%{&1 | backends: Map.delete(&1.backends, id)})

  @doc false
  @spec put_intent(intent :: Intent.t()) :: :ok
  def put_intent(%Intent{name: name} = intent) do
    update(fn topology ->
      declared = topology |> Map.get(:declared_intents, topology.intents) |> Map.put(name, intent)

      topology
      |> put_in([:intents, name], intent)
      |> Map.put(:declared_intents, declared)
    end)
  end

  defp update(fun), do: GenServer.call(__MODULE__, {:update, fun})

  ## Server

  @impl true
  def init(_opts) do
    # Cooldowns are read per candidate per request but *written* per failing
    # attempt — which is to say, during exactly the failover storms when the
    # candidate loop is hottest. Optimize for both sides.
    :ets.new(@cooldowns, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    # Credential cursors: one `update_counter/4` per request to a backend with
    # a credential pool, and no other reader, so write-concurrent only.
    :ets.new(@cursors, [:named_table, :set, :public, write_concurrency: true])

    # Log markers: written once per distinct term and read on the request
    # path, so the same concurrency posture as the cooldowns.
    :ets.new(@warnings, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    waiting = load_config()
    {:ok, arm_transition_retry(%{transition_retry: nil}, waiting)}
  end

  @impl true
  def handle_call(:refresh_catalogue, _from, state) do
    PlanCache.reset()
    {:reply, :ok, arm_transition_retry(state, load_config())}
  end

  def handle_call(:reload, _from, state) do
    PlanCache.reset()
    :ets.delete_all_objects(@cooldowns)
    waiting = load_config()
    {:reply, :ok, arm_transition_retry(state, waiting)}
  end

  def handle_call({:update, fun}, _from, state) do
    result = retirement_result(fun.(current()), current())
    {:reply, :ok, arm_transition_retry(state, result)}
  end

  @impl true
  def handle_info({:retry_resource_transitions, token}, state) do
    case Map.get(state, :transition_retry) do
      %{token: ^token} ->
        result = retry_transitions(state)
        {:noreply, arm_transition_retry(Map.put(state, :transition_retry, nil), result)}

      _superseded ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp retry_transitions(state) do
    proposed = Map.get(state, :pending_topology)

    cond do
      Map.get(state, :transition_kind) == :retirement -> retirement_result(current(), current())
      proposed && proposed.config == GatewayConfig.current() -> publication_result(proposed)
      true -> load_config()
    end
  end

  defp arm_transition_retry(state, %{waiting: waiting, topology: topology, kind: kind}) do
    state
    |> Map.put(:transition_kind, if(waiting, do: kind))
    |> Map.put(:pending_topology, if(waiting and kind == :authoritative, do: topology))
    |> arm_transition_retry(waiting)
  end

  defp arm_transition_retry(state, waiting) do
    timer = Map.get(state, :transition_retry)

    cond do
      waiting and is_nil(timer) ->
        token = make_ref()

        ref =
          Process.send_after(self(), {:retry_resource_transitions, token}, @transition_retry_ms)

        Map.put(state, :transition_retry, %{timer: ref, token: token})

      waiting ->
        state

      true ->
        if timer, do: Process.cancel_timer(timer.timer)

        state
        |> Map.put(:transition_retry, nil)
        |> Map.put(:transition_kind, nil)
        |> Map.put(:pending_topology, nil)
    end
  end

  defp load_config do
    config = GatewayConfig.current()
    Policy.validate!(config)

    {backends, rejected} = load_backends(Keyword.get(config, :backends, []))

    # Topology and Dispatch settings arrive independently on peers. Structural
    # and shared-cost validation remains strict, while request admission refuses
    # a missing migrated resource policy until that cache publication arrives.
    # Administrator preflight still validates the combined policy proposal.
    FleetConfig.validate_groups!(Map.values(backends))

    aliases =
      config
      |> Keyword.get(:aliases, [])
      |> Map.new(fn alias_config ->
        model_alias = ModelAlias.from_config!(alias_config)
        {model_alias.name, model_alias}
      end)

    Capability.replace_declared(Keyword.get(config, :declared_capabilities, []))

    intent_configs = Keyword.get(config, :intents, [])
    ensure_unique!(intent_configs, :name, "intent")

    intents =
      Map.new(intent_configs, fn intent_config ->
        intent = Intent.from_config!(intent_config)
        {intent.name, intent}
      end)

    SubscriptionPool.validate_members!(Map.values(intents), Map.values(backends))

    route_name_counts =
      Enum.frequencies(Map.keys(aliases) ++ Map.keys(intents))

    catalog_defaults =
      validate_catalog_defaults!(Keyword.get(config, :catalog_defaults, %{}), route_name_counts)

    mappings = Keyword.get(config, :intent_mappings, [])
    ensure_unique!(mappings, :id, "intent mapping")

    intent_mappings =
      Map.new(mappings, fn mapping ->
        mapping = validate_mapping!(mapping)

        unless Map.has_key?(intents, mapping.intent) do
          raise ArgumentError,
                "intent mapping #{inspect(mapping.id)} names undeclared intent #{inspect(mapping.intent)}"
        end

        {mapping.id, mapping}
      end)

    baseline = parse_baseline(Keyword.get(config, :baseline))

    # Credential cursors restart with the topology they rotate over, while
    # readers continue on the old snapshot; everything above has validated, so
    # the publish below cannot fail halfway. A request never observes a
    # half-loaded registry during a UI save.
    :ets.delete_all_objects(@cursors)

    {private_backends, targets} = Connections.runtime(Connections.list(), Map.values(backends))

    publication_result(%{
      config: config,
      backends: Map.merge(backends, private_backends),
      intelligence_targets: targets,
      subscription_owners:
        SubscriptionPool.owners!(Keyword.get(config, :subscription_owners, %{})),
      aliases: aliases,
      intents: intents,
      declared_intents: intents,
      # Projected from Postgres by `Ixway.Execution.ProjectProfiles`, never
      # from the topology, so a topology reload keeps the set it last had.
      project_intents: Map.get(current(), :project_intents, %{}),
      catalog_defaults: catalog_defaults,
      intent_mappings: intent_mappings,
      baseline: baseline,
      rejected_backends: rejected
    })
  end

  defp publication_result(topology) do
    result = publish_runtime(topology)
    %{result | topology: topology}
  end

  # A peer can miss every intermediate maintenance edit and later receive only
  # the latest committed topology. Admin preflight checks publication intent;
  # adopting that trusted snapshot must not replay historical checks or crash
  # this node. Keep both capacity domains closed until its old work finishes.
  defp publish_runtime(topology) do
    previous_snapshot = current()
    previous = previous_snapshot.backends

    waiting =
      topology.backends
      |> Enum.flat_map(&resource_transition(&1, previous))
      |> Enum.filter(&local_transition_busy?(&1, previous))
      |> Enum.sort_by(& &1.previous.id)

    topology =
      topology
      |> Map.put(:backends, quarantine_transitions(topology.backends, waiting))
      |> Map.put(:pending_resource_transitions, Enum.map(waiting, &transition_diagnostic/1))

    result = retirement_result(topology, previous_snapshot)

    if waiting == [],
      do: result,
      else: %{result | waiting: true, kind: :authoritative}
  end

  # Removing an endpoint removes its serving authority immediately, but its
  # old physical work remains in the resource index until fresh leases drain.
  # Retirement retries operate on the published topology, never AppEnv, so a
  # direct deletion cannot be resurrected merely to clean accounting metadata.
  defp retirement_result(topology, previous) do
    retained = retained_resource_members(topology.backends, previous)
    held = retained_engine_origins(retained, previous)

    topology =
      Map.merge(topology, %{retained_resource_members: retained, retained_engine_origins: held})

    publish(topology)
    %{waiting: map_size(retained) > 0, topology: topology, kind: :retirement}
  end

  defp retained_resource_members(backends, previous) do
    members =
      Map.get(previous, :resource_members) ||
        Enum.group_by(
          previous.backends,
          fn {_id, backend} -> Backend.capacity_key(backend) end,
          fn {id, _backend} -> id end
        )

    Enum.reduce(members, %{}, fn {key, ids}, retained ->
      dispatch_busy = Dispatch.snapshot(key).active > 0

      kept =
        Enum.filter(ids, fn id ->
          retired_member?(backends, key, id) and
            (dispatch_busy or InFlight.depth(id) > 0 or FleetDepth.remote_depth(id) > 0)
        end)

      if kept == [], do: retained, else: Map.put(retained, key, Enum.sort(kept))
    end)
  end

  # Private revisions have different serving IDs. Until the removed lease
  # drains, a rename or a new group must not reopen the same physical engine.
  # Keep only endpoint identities, never a retired credential or serving route.
  defp retained_engine_origins(retained, previous) do
    old = Map.get(previous, :retained_engine_origins, %{})

    for {group, ids} <- retained,
        id <- ids,
        origin = old[{group, id}] || local_origin(previous.backends[id]),
        do: {{group, id}, origin},
        into: %{}
  end

  defp local_origin(nil), do: nil

  defp local_origin(backend) do
    if Backend.local?(backend) and is_binary(backend.base_url),
      do: Connections.origin(backend.base_url)
  end

  defp draining_replacements(_ordered, held) when map_size(held) == 0, do: %{}

  defp draining_replacements(ordered, held) do
    groups =
      for {_id, backend} <- ordered,
          endpoint = local_origin(backend),
          group = Backend.capacity_key(backend),
          {{previous_group, _id}, ^endpoint} <- held,
          group != previous_group,
          into: MapSet.new(),
          do: group

    for {id, backend} <- ordered,
        MapSet.member?(groups, Backend.capacity_key(backend)),
        into: %{},
        do: {id, %{backend | lifecycle: :draining}}
  end

  defp retired_member?(backends, key, id) do
    case Map.get(backends, id) do
      nil -> true
      backend -> Backend.capacity_key(backend) != key
    end
  end

  defp resource_transition({id, backend}, previous) do
    case Map.get(previous, id) do
      nil ->
        []

      old ->
        old = Backend.normalize(old)
        from = Backend.capacity_key(old)
        to = Backend.capacity_key(backend)
        if from == to, do: [], else: [%{previous: old, from: from, to: to}]
    end
  end

  defp local_transition_busy?(transition, previous) do
    dispatch_busy = Dispatch.snapshot(transition.from).active > 0

    dispatch_busy or
      Enum.any?(previous, fn {_id, backend} ->
        Backend.capacity_key(backend) == transition.from and
          InFlight.depth(backend.id) > 0
      end)
  end

  defp quarantine_transitions(backends, []), do: backends

  defp quarantine_transitions(backends, waiting) do
    moved = Map.new(waiting, &{&1.previous.id, &1.previous})
    affected = MapSet.new(Enum.flat_map(waiting, &[&1.from, &1.to]))

    Map.new(backends, fn {id, proposed} ->
      backend = Map.get(moved, id, proposed)

      if MapSet.member?(affected, Backend.capacity_key(backend)),
        do: {id, %{backend | lifecycle: :draining}},
        else: {id, backend}
    end)
  end

  defp transition_diagnostic(transition) do
    %{
      backend: transition.previous.id,
      from: transition.from,
      to: transition.to,
      reason: :local_work_outstanding
    }
  end

  # The one write. `put/2` of a term equal to the published one returns
  # without replacing it (and so without the global GC), which is what keeps
  # a reload that changed nothing — a peer's broadcast of the same save — free.
  defp publish(topology) do
    :persistent_term.put(@topology, derive(topology))
  end

  # Everything a request would otherwise recompute per read. A pure function
  # of the loaded fields, so an unchanged topology derives an equal term.
  defp derive(topology) do
    ordered =
      topology.backends
      |> Enum.map(fn {id, backend} -> {id, Backend.normalize(backend)} end)
      |> Enum.sort_by(fn {_id, backend} -> {Backend.priority(backend), Backend.id(backend)} end)

    {intents, owners} = merged_intents(topology)
    draining = draining_replacements(ordered, Map.get(topology, :retained_engine_origins, %{}))
    raw = Map.new(ordered)

    public =
      for {id, backend} <- ordered,
          not Connections.private?(id),
          do: {id, Map.get(draining, id, backend)}

    backends = Enum.map(public, &elem(&1, 1))

    intents =
      Map.new(intents, fn {name, intent} -> {name, SubscriptionPool.expand(intent, backends)} end)

    Map.merge(topology, %{
      intents: intents,
      declared_intents: Map.get(topology, :declared_intents, topology.intents),
      project_intents: Map.get(topology, :project_intents, %{}),
      intent_owners: owners,
      pool_target_policies: pool_target_policies(intents),
      pending_resource_transitions: Map.get(topology, :pending_resource_transitions, []),
      backends: raw,
      dispatch_backends: Map.merge(raw, draining),
      backend_list: backends,
      serving: serving_index(public),
      intelligence_judges:
        intelligence_judges(Map.get(topology, :declared_intents, topology.intents)),
      batch_providers:
        for(
          backend <- backends,
          Backend.batch_provider?(backend),
          into: MapSet.new(),
          do: backend.id
        ),
      resource_members:
        Enum.group_by(
          ordered,
          fn {_id, backend} -> Backend.capacity_key(backend) end,
          &elem(&1, 0)
        )
        |> Map.merge(Map.get(topology, :retained_resource_members, %{}), fn _key, ids, retained ->
          Enum.sort(Enum.uniq(ids ++ retained))
        end),
      retained_resource_members: Map.get(topology, :retained_resource_members, %{}),
      resource_cost_models: resource_cost_models(ordered),
      alias_list: topology.aliases |> Map.values() |> Enum.sort_by(& &1.name),
      intent_list: intents |> Map.values() |> Enum.sort_by(& &1.name),
      mapping_list: topology.intent_mappings |> Map.values() |> Enum.sort_by(& &1.id)
    })
  end

  defp intelligence_judges(intents) do
    for {_name, %{strategy: {strategy, opts}}} <- intents,
        chat_judge?(strategy, opts),
        Connections.private?(opts[:model]),
        into: MapSet.new(),
        do: opts[:model]
  end

  defp chat_judge?(Classifier, opts),
    do: Keyword.get(opts, :call, :deferred) in [:deferred, :blocking]

  defp chat_judge?(Escalation, opts), do: opts[:call] == :deferred
  defp chat_judge?(_strategy, _opts), do: false

  defp pool_target_policies(intents) do
    intents
    |> Enum.reduce(%{}, fn {name, intent}, policies ->
      Enum.reduce(intent.targets, policies, fn target, policies ->
        pair = {target.backend, target.model}
        policy = Map.get(policies, pair, %{owners: %{}, shared_profiles: MapSet.new()})

        Map.put(policies, pair, add_pool_target_policy(policy, intent.subscription_pool, name))
      end)
    end)
    |> Enum.reject(fn {_pair, policy} -> map_size(policy.owners) == 0 end)
    |> Map.new(fn {pair, policy} ->
      {pair,
       %{policy | shared_profiles: policy.shared_profiles |> MapSet.to_list() |> Enum.sort()}}
    end)
  end

  defp add_pool_target_policy(policy, %{"scope" => "user", "scope_id" => owner}, name) do
    owners = Map.update(policy.owners, owner, MapSet.new([name]), &MapSet.put(&1, name))
    %{policy | owners: owners}
  end

  defp add_pool_target_policy(policy, _scope, name),
    do: %{policy | shared_profiles: MapSet.put(policy.shared_profiles, name)}

  # The topology's intents plus every project-built one whose name no
  # topology route already holds: an organization route always wins. Pure in
  # the loaded fields, like the rest of `derive/1`.
  defp merged_intents(topology) do
    declared = Map.get(topology, :declared_intents, topology.intents)
    taken = MapSet.new(Map.keys(declared) ++ Map.keys(topology.aliases))

    Enum.reduce(Map.get(topology, :project_intents, %{}), {declared, %{}}, fn
      {name, %{intent: intent, project_id: project_id}}, {intents, owners} ->
        if MapSet.member?(taken, name),
          do: {intents, owners},
          else: {Map.put(intents, name, intent), Map.put(owners, name, project_id)}
    end)
  end

  defp resource_cost_models(ordered) do
    Enum.reduce(ordered, %{}, fn {_id, backend}, models ->
      if is_map(backend.cost_model),
        do: Map.put_new(models, Backend.capacity_key(backend), backend.cost_model),
        else: models
    end)
  end

  # model → keys into `backends` for the backends serving it, in
  # `backend_list` order. Keys, not structs: a catalogue-following backend is
  # listed under every model in its catalogue, and any copy of the term that
  # did not preserve sharing would repeat the struct — catalogue and all —
  # under each of them.
  defp serving_index(ordered) do
    ordered
    |> Enum.reverse()
    |> Enum.reduce(%{}, fn {id, backend}, index ->
      backend
      |> Backend.served_models()
      |> Enum.dedup()
      |> Enum.reduce(index, fn model, acc -> Map.update(acc, model, [id], &[id | &1]) end)
    end)
  end

  defp current do
    case :persistent_term.get(@topology, nil) do
      nil -> unpublished()
      topology -> topology
    end
  end

  defp unpublished do
    derive(%{
      config: Application.get_env(:ixway, Ixway.Gateway, []),
      backends: %{},
      aliases: %{},
      intents: %{},
      catalog_defaults: %{},
      intent_mappings: %{},
      baseline: nil,
      rejected_backends: []
    })
  end

  @doc """
  Every backend in the effective topology that could not be built, as
  `%{id, reason}`.

  A stored topology is refused before it is saved, so this is normally empty.
  It fills when a topology that *was* valid stops being so — an upgrade that
  tightens a rule, the way ADR-0111 did to model patterns.
  """
  @spec rejected_backends() :: [%{id: String.t(), reason: String.t()}]
  def rejected_backends, do: current().rejected_backends

  # A malformed backend is skipped, not fatal. The alternative is a node that
  # cannot boot, which takes the settings UI and `mix` down with it and leaves
  # an operator no way in to fix the very document that is wrong — and every
  # other backend stops serving for one backend's typo. This mirrors the
  # environment layer's total resolution (ADR-0032): an operator setting that
  # cannot be read is reported, never raised through a supervision tree.
  #
  # `Settings.put/4` still refuses an invalid proposal outright, so this is
  # reached by a document that was valid when written, not by a bad edit.
  defp load_backends(configs) do
    {loaded, rejected} =
      Enum.reduce(configs, {[], []}, fn backend_config, {loaded, rejected} ->
        try do
          backend = Backend.from_config!(backend_config)
          {[{backend.id, backend} | loaded], rejected}
        rescue
          error in [ArgumentError, KeyError] ->
            id = Map.get(backend_config, :id) || Map.get(backend_config, "id") || "(unnamed)"
            reason = Exception.message(error)

            Logger.error("ixway: backend #{id} was not loaded — #{reason}")
            {loaded, [%{id: to_string(id), reason: reason} | rejected]}
        end
      end)

    {Map.new(loaded), Enum.reverse(rejected)}
  end

  @doc false
  @spec validate_catalog_defaults!(map(), %{optional(String.t()) => pos_integer()}) :: map()
  def validate_catalog_defaults!(defaults, route_name_counts)
      when is_map(defaults) and is_map(route_name_counts) do
    Map.new(defaults, fn
      {dialect, model}
      when dialect in @catalog_dialects and is_binary(model) and model != "" ->
        case Map.get(route_name_counts, model, 0) do
          1 ->
            :ok

          0 ->
            raise ArgumentError,
                  "catalog default #{inspect(dialect)} must name a configured alias or intent, got #{inspect(model)}"

          count ->
            raise ArgumentError,
                  "catalog default #{inspect(dialect)} is ambiguous: #{inspect(model)} names #{count} routing abstractions"
        end

        {dialect, model}

      {dialect, model} ->
        raise ArgumentError,
              "catalog default needs an ingress dialect and non-empty model id, got #{inspect({dialect, model})}"
    end)
  end

  defp validate_mapping!(%{id: id, pattern: pattern, intent: intent} = mapping)
       when is_binary(id) and id != "" and is_binary(pattern) and pattern != "" and
              is_binary(intent) do
    mapping
  end

  defp validate_mapping!(mapping) do
    raise ArgumentError,
          "intent mapping needs non-empty string id, pattern, and intent; got #{inspect(mapping)}"
  end

  defp ensure_unique!(entries, key, label) do
    values = Enum.map(entries, &Map.get(&1, key))

    if length(values) != length(Enum.uniq(values)) do
      raise ArgumentError, "#{label} #{key}s must be unique"
    end
  end

  defp pattern_match?("*", _model), do: true

  defp pattern_match?(pattern, model) do
    case String.split(pattern, "*", parts: 2) do
      [exact] -> exact == model
      [prefix, ""] -> String.starts_with?(model, prefix)
      [prefix, suffix] -> String.starts_with?(model, prefix) and String.ends_with?(model, suffix)
    end
  end

  # The counterfactual is always-on and mandatory, never an optional
  # panel. It shipped as `baseline: nil` in config.exs, absent from
  # runtime.exs, and silent — so a default production deployment recorded no
  # billing substrate at all and looked entirely healthy doing it. The gateway
  # still starts without one (the OSS proxy is useful without a contract), but
  # it no longer does so quietly.
  defp parse_baseline(nil) do
    # Silenced only in test, where most modules deliberately configure a nil
    # baseline. Quieting it anywhere else would defeat the point.
    if Application.get_env(:ixway, :warn_missing_baseline, true) do
      warn_missing_baseline()
    end

    nil
  end

  defp parse_baseline(config), do: Baseline.from_config!(config)

  defp warn_missing_baseline do
    Logger.warning("""
    No counterfactual baseline is declared, so there is no fallback baseline.

    Savings are measured against the model each request asked for \
    (ADR-0270). A request that named a routing profile, an alias or a model \
    with no price will record baseline_unpriced: true and contribute nothing \
    to the savings ledger. That is correct for a gateway-only deployment and \
    wrong for one whose operator reports measured savings or settles savings \
    terms on them, where the substrate cannot be reconstructed after the fact.

    Declare one under `config :ixway, Ixway.Gateway, baseline: %{model: "...", \
    effective_from: ~U[...]}`.
    """)
  end
end
