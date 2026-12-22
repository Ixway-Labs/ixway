defmodule Ixway.Gateway.Capability do
  @moduledoc """
  What a given model can actually do on a given backend, and how sure we are
  (docs/local-inference-fleet.md).

  Capability is a property of **(model × backend)**, not of either alone. The
  same weights served by two engines differ: one build has vision compiled in
  and the other does not, one exposes tool calling and the other rejects the
  field. That is why backends are first-class rather than routing to model
  strings.

  ## Provenance is the point

  Every descriptor carries how it was learned:

  - `:verified` — the engine was asked. Ollama's `/api/show` returns
    artifact-derived capabilities (`tools`, `vision`, `thinking`, …), which is
    as close to ground truth as anything short of sending a request.
  - `:declared` — an operator wrote it down. Trusted, but it is a claim.
    Declarations are loaded with the configured topology. Quality classes
    remain operator claims even when an engine verifies technical features.
  - `:observed` — a client asked for it and a `fail_open` key default served
    it (ADR-0083 decision 3). It answers "does ixway know this model exists"
    and *nothing else*: the descriptor carries no capabilities and no class,
    `put/5` still refuses to write one, and `class?/3` and
    `class_at_least?/3` still fail the pair, because the OSS core never
    invents a capability class. `Ixway.Observe.ObservedModels.warm/0` writes
    these, and only where no operator descriptor already stands.
  - `:unknown` — nobody said. **Never treated as "cannot".**

  That last rule is the one that matters. Treating silence as incapability
  would route around every backend nobody has probed yet — on a fresh
  installation, most of them — and the failure would look like a capacity
  problem rather than a missing descriptor. So an unknown capability lets the
  request through and lets the upstream be the authority. The cost of being
  wrong is one failed request with a real error message; the cost of the
  opposite is a silently unusable backend.
  """

  alias Ixway.Gateway.RequestFacts

  @table __MODULE__.Descriptors

  @typedoc "Capabilities worth routing on. Others are recorded but not gated."
  @type capability :: :tools | :vision | :thinking | :audio | :completion

  @type provenance :: :verified | :declared | :observed | :unknown

  @type capability_class :: :light | :standard | :frontier

  # Least to most capable. `class_at_least?/3` reads a floor off this, so the
  # order is the vocabulary's meaning rather than an incidental listing.
  @class_order [:light, :standard, :frontier]

  @doc "The capability classes, least capable first."
  @spec class_order() :: [capability_class()]
  def class_order, do: @class_order

  @type descriptor :: %{
          capabilities: MapSet.t(capability()),
          provenance: provenance(),
          class: capability_class() | nil
        }

  @doc false
  @spec ensure_table() :: :ok
  def ensure_table do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Records what `model` can do on `backend_id`, and how that was learned.

  Accepts `:verified` and `:declared` only. `:observed` is not a claim and
  has no capabilities to record, so it goes through `put_observed/2` — which
  cannot overwrite — rather than through here, which always does.
  """
  @spec put(
          backend_id :: String.t(),
          model :: String.t(),
          [capability()],
          provenance(),
          capability_class() | nil
        ) :: :ok
  def put(backend_id, model, capabilities, provenance, class \\ nil)

  def put(backend_id, model, capabilities, provenance, class)
      when is_binary(backend_id) and is_binary(model) and is_list(capabilities) and
             provenance in [:verified, :declared] and
             class in [nil, :light, :standard, :frontier] do
    descriptor = %{capabilities: MapSet.new(capabilities), provenance: provenance, class: class}
    :ets.insert(@table, {{backend_id, model}, descriptor})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Verifies technical features without erasing the operator's quality class."
  @spec put_verified(String.t(), String.t(), [capability()]) :: :ok
  def put_verified(backend_id, model, capabilities)
      when is_binary(backend_id) and is_binary(model) and is_list(capabilities) do
    verify_features({backend_id, model}, MapSet.new(capabilities))
  rescue
    ArgumentError -> :ok
  end

  defp verify_features(pair, capabilities) do
    case :ets.lookup(@table, pair) do
      [{^pair, previous}] ->
        next = %{previous | capabilities: capabilities, provenance: :verified}

        if :ets.select_replace(@table, [{{pair, previous}, [], [{:const, {pair, next}}]}]) == 0,
          do: verify_features(pair, capabilities),
          else: :ok

      [] ->
        descriptor = %{capabilities: capabilities, provenance: :verified, class: nil}

        if :ets.insert_new(@table, {pair, descriptor}),
          do: :ok,
          else: verify_features(pair, capabilities)
    end
  end

  @doc """
  Notes that a model was served on a backend, without claiming anything about it.

  ADR-0083 decision 3. Writes an empty, unclassed `:observed` descriptor
  **only if the pair has none** — an operator's `:declared` entry and a
  probe's `:verified` one must never be downgraded to observed by a client
  sending the model's name. ETS has no insert-if-absent that also carries a
  value under a plain `:set` table, so `:ets.insert_new/2` is the primitive:
  it is atomic against a concurrent writer in a way a `describe/2` read
  followed by an insert is not.

  Refuses a class and a capability list by construction rather than by
  argument, which is the point — see `put/5` for the descriptors that make
  claims.
  """
  @spec put_observed(backend_id :: String.t(), model :: String.t()) :: :ok
  def put_observed(backend_id, model) when is_binary(backend_id) and is_binary(model) do
    descriptor = %{capabilities: MapSet.new(), provenance: :observed, class: nil}
    :ets.insert_new(@table, {{backend_id, model}, descriptor})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "The descriptor for `{backend_id, model}`, or an `:unknown` one."
  @spec describe(backend_id :: String.t(), model :: String.t()) :: descriptor()
  def describe(backend_id, model) when is_binary(backend_id) and is_binary(model) do
    case :ets.lookup(@table, {backend_id, model}) do
      [{_key, descriptor}] -> descriptor
      [] -> %{capabilities: MapSet.new(), provenance: :unknown, class: nil}
    end
  rescue
    ArgumentError -> %{capabilities: MapSet.new(), provenance: :unknown, class: nil}
  end

  @doc "Whether a positively described pair belongs to exactly the named capability class."
  @spec class?(String.t(), String.t(), capability_class()) :: boolean()
  def class?(backend_id, model, class) do
    case describe(backend_id, model) do
      %{class: ^class, provenance: provenance} when provenance != :unknown -> true
      _ -> false
    end
  end

  @doc """
  Whether a positively described pair is *at least* the named capability class.

  Classes are ordered `light < standard < frontier`, and an intent's
  `capability` (or an `x-ixway-capability` header) names the **least capable
  class the client accepts** — so a `:standard` request admits a `:frontier`
  target and refuses a `:light` one. Exact matching made a two-tier pool on
  one intent unroutable, which is the wrong reading of a floor.

  Still fail-closed on the way that matters: an undescribed pair, or one
  whose descriptor carries no class, is refused. Unknown means "cannot" here
  and only here — a class is a claim about quality that nobody can infer from
  silence, unlike `supports?/3`, where silence lets the upstream be the
  authority (docs/local-inference-fleet.md).
  """
  @spec class_at_least?(String.t(), String.t(), capability_class()) :: boolean()
  def class_at_least?(backend_id, model, floor) when floor in @class_order do
    case describe(backend_id, model) do
      %{class: class, provenance: provenance} when provenance != :unknown and class != nil ->
        rank(class) >= rank(floor)

      _undescribed_or_unclassed ->
        false
    end
  end

  defp rank(class), do: Enum.find_index(@class_order, &(&1 == class))

  @doc "Replaces config-declared descriptors without erasing live verified probes."
  @spec replace_declared([map()]) :: :ok
  def replace_declared(descriptors) when is_list(descriptors) do
    ensure_table()

    # Put first, then prune. Deleting every declaration before re-putting it
    # left a declared pair reading `:unknown` — "yes" to every capability —
    # for the length of the loop, on every topology reload.
    Enum.each(descriptors, fn descriptor ->
      put(
        descriptor.backend,
        descriptor.model,
        Map.get(descriptor, :capabilities, []),
        :declared,
        Map.get(descriptor, :class)
      )
    end)

    declared = MapSet.new(descriptors, &{&1.backend, &1.model})

    # Matched on provenance as well as key, so a probe that replaced a stale
    # declaration between the select and the delete is not deleted with it.
    for pair <- :ets.select(@table, [{{:"$1", %{provenance: :declared}}, [], [:"$1"]}]),
        not MapSet.member?(declared, pair) do
      :ets.select_delete(@table, [{{pair, %{provenance: :declared}}, [], [true]}])
    end

    :ok
  end

  @doc """
  Whether `{backend_id, model}` can serve a request needing `capability`.

  **Unknown means yes.** Only a positive descriptor that omits the capability
  is treated as a refusal, because silence is absence of information rather
  than evidence of absence — and routing around every unprobed backend would
  be a far larger failure than one request meeting a real upstream error.

  `:observed` means yes for the same reason and is not a "positive
  descriptor": nobody asked the engine and nobody wrote anything down, so its
  empty capability set is silence wearing a row (ADR-0083 decision 3).
  Reading it as a refusal would make the act of serving a new model once the
  thing that stops it being served again.
  """
  @spec supports?(backend_id :: String.t(), model :: String.t(), capability()) :: boolean()
  def supports?(backend_id, model, capability) do
    case describe(backend_id, model) do
      %{provenance: provenance} when provenance in [:unknown, :observed] -> true
      %{capabilities: capabilities} -> MapSet.member?(capabilities, capability)
    end
  end

  @doc """
  Which capabilities a parsed request actually needs.

  Deliberately narrow: only the ones whose absence makes a request fail
  outright. Sampling knobs a backend ignores are not capabilities, they are
  degradations, and routing around them would cost more than it saves.
  """
  @spec required(parsed_body :: map()) :: [capability()]
  def required(body), do: RequestFacts.project(body).required_capabilities

  @doc "Every recorded descriptor, for `mix ixway.probe_capabilities` output and tests."
  @spec all() :: [{{String.t(), String.t()}, descriptor()}]
  def all do
    :ets.tab2list(@table)
  rescue
    ArgumentError -> []
  end

  @doc false
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end
end
