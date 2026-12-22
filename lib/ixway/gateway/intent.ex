defmodule Ixway.Gateway.Intent do
  @moduledoc """
  The static client contract for intent-addressed requests.

  An intent is a model-namespace id plus deterministic, operator-declared
  candidate order. `capability` names the **least capable class the client
  accepts** — a floor, so a `:standard` intent may hold a `:frontier` target
  and a two-tier pool is one intent rather than two. It is deliberately
  unrelated to provider `effort` or `reasoning_effort`, which remains an
  ordinary dialect field passed to the selected model.

  Three fields configure how that order is *reordered*:

    * `strategy` — `{module, opts}` naming an `Ixway.Gateway.Routing.Strategy`.
      Defaults to `Ixway.Gateway.Routing.Declared`, which is the declared
      order itself.
    * `mode` — `:shadow` (default) computes and records the strategy's
      ranking while dispatching declared order; `:enforce` dispatches it.
    * `pin` — `true` (default) keeps a session on the first target chosen for
      it. A per-turn strategy needs `pin: false` to act on anything but a
      session's first request, and that is the operator's explicit choice.

  A fourth field decides what the *client's* model means when an operator's
  default intent overrides it. `requested_tier` is `:floor` (the default —
  ADR-0083 unchanged: the class the client's model is declared at is a floor
  the default may raise above but never route below) or `:hint` (ADR-0088:
  the class is recorded and nothing else, so the whole pool reaches the
  strategy and its ranking decides the tier). `:hint` is legal only with
  `mode: :enforce`, and that is refused at boot rather than on the request
  path — waiving the floor while every strategy sits in shadow dispatches
  declared order with nothing deciding, which is precisely the downgrade
  ADR-0083 exists to prevent.

  The waiver lives in `constraints/4` rather than in the plug, because this
  is the one place a requested class ever becomes `constraints.capability`
  and the router filters candidates on nothing else. The plug passes the
  class down on the default path exactly as it did before ADR-0088.
  """

  @enforce_keys [:name, :capability, :targets]
  alias Ixway.Gateway.{Fallback, SubscriptionPool}

  defstruct [
    :name,
    :capability,
    :targets,
    subscription_pool: nil,
    fallbacks: %{},
    display_name: nil,
    latency: nil,
    residency: :any,
    max_cost_per_mtok: nil,
    # `default_strategy/0`, not a literal here: naming a module in a struct
    # default is a *compile-time* reference, and `mix xref graph --label
    # compile-connected` rightly refuses one — it would make every strategy
    # edit recompile everything that builds an intent.
    strategy: nil,
    mode: :shadow,
    pin: true,
    requested_tier: :floor,
    # Model quality is decided above placement. Placement can only permute
    # already eligible, explicitly equivalent replicas and approved tiers.
    placement: :off,
    local_first: false
  ]

  @capability_classes [:light, :standard, :frontier]
  @request_capabilities [:tools, :vision, :thinking, :audio, :completion]
  @routing_modes [:shadow, :enforce]
  @requested_tiers [:floor, :hint]
  @interactive_slo_ms 2_000

  @type capability_class :: :light | :standard | :frontier
  @type target :: %{backend: String.t(), model: String.t()}
  @type t :: %__MODULE__{
          name: String.t(),
          capability: capability_class(),
          targets: [target()],
          subscription_pool: map() | nil,
          fallbacks: %{optional(:safety | :capacity) => target()},
          display_name: String.t() | nil,
          latency: :interactive | :batch | pos_integer() | nil,
          residency: :any | :local_only,
          max_cost_per_mtok: Decimal.t() | nil,
          # nil only between `struct!/2` and the normalization in
          # `from_config!/1`, which is the only constructor.
          strategy: {module(), keyword()} | nil,
          mode: :shadow | :enforce,
          pin: boolean(),
          placement: :off | :shadow | :enforce,
          local_first: boolean(),
          requested_tier: :floor | :hint
        }

  @typedoc """
  The hard constraints one request routes under.

  `capability_source` is present only on the key-default path (ADR-0083): it
  names which of the intent, an `x-ixway-capability` header, or the client's
  own model supplied the capability floor in force.

  `requested_tier` and `requested_class` appear together, on that same path
  and only under `requested_tier: :hint` (ADR-0088 decision 3): the class the
  client's model is declared at, recorded beside the fact that it was a hint,
  so a reader computes the delta the strategy chose without re-deriving it
  from the catalogue.

  `floor_reinstated` is written by `Ixway.Gateway.Router`, never here, and
  only on a hint decision whose strategy did not decide (ADR-0088's
  correction): it names the strategy's own fallback reason, and it is why
  `capability` and `capability_source` on that decision read as a floor the
  requested model supplied after all.
  """
  @type constraints :: %{
          :capability => capability_class() | nil,
          :residency => :any | :local_only | nil,
          :slo_ms => pos_integer() | nil,
          :max_cost_per_mtok => Decimal.t() | nil,
          :required_capabilities => [atom()],
          optional(:capability_source) => :intent | :header | :requested_model,
          optional(:requested_tier) => :hint,
          optional(:requested_class) => capability_class(),
          optional(:floor_reinstated) => atom() | String.t()
        }

  @doc """
  Builds and validates an intent from config.

  `namespace:` names a project slug whose built profiles this is (ADR-0250
  decision 3): the name must then start with `<slug>/` instead of `ixway/`.
  """
  @spec from_config!(map(), keyword()) :: t()
  def from_config!(%{} = config, opts \\ []) do
    config = normalize_cost(config)
    intent = struct!(__MODULE__, config)

    validate_name!(intent.name, Keyword.get(opts, :namespace))

    unless intent.capability in @capability_classes do
      raise ArgumentError,
            "intent #{intent.name}: capability must be one of #{inspect(@capability_classes)}"
    end

    unless intent.residency in [:any, :local_only] do
      raise ArgumentError, "intent #{intent.name}: residency must be :any or :local_only"
    end

    if intent.targets == [] do
      raise ArgumentError, "intent #{intent.name}: needs at least one target"
    end

    Enum.each(intent.targets, fn
      %{backend: backend, model: model} when is_binary(backend) and is_binary(model) -> :ok
      target -> raise ArgumentError, "intent #{intent.name}: bad target #{inspect(target)}"
    end)

    unless intent.mode in @routing_modes do
      raise ArgumentError,
            "intent #{intent.name}: mode must be one of #{inspect(@routing_modes)}"
    end

    unless is_boolean(intent.pin) do
      raise ArgumentError, "intent #{intent.name}: pin must be true or false"
    end

    %{intent | strategy: intent.strategy || default_strategy()}
    |> validate_strategy!()
    |> validate_latency!()
    |> validate_requested_tier!()
    |> validate_placement!()
    |> Fallback.validate!()
    |> validate_strategy_targets!()
    |> SubscriptionPool.validate_profile!()
  end

  @doc "Validates opt-in placement independently of model strategy enforcement."
  @spec validate_placement!(map()) :: map()
  def validate_placement!(intent) do
    unless Map.get(intent, :placement, :off) in [:off, :shadow, :enforce],
      do: raise(ArgumentError, "intent #{intent.name}: placement must be off, shadow or enforce")

    unless is_boolean(Map.get(intent, :local_first, false)),
      do: raise(ArgumentError, "intent #{intent.name}: local_first must be a boolean")

    if Map.get(intent, :local_first, false) and Map.get(intent, :placement, :off) == :off,
      do:
        raise(
          ArgumentError,
          "intent #{intent.name}: local_first requires placement shadow or enforce"
        )

    intent
  end

  @doc "Refuses cache-observation dispatch in both file and stored topology configs."
  @spec validate_cache_shadow_mode!(t() | map()) :: t() | map()
  def validate_cache_shadow_mode!(
        %{strategy: {Ixway.Gateway.Routing.CacheShadow, _}, mode: mode} = intent
      )
      when mode != :shadow do
    raise ArgumentError, "intent #{intent.name}: cache shadow strategy cannot enforce routing"
  end

  def validate_cache_shadow_mode!(intent), do: intent

  @doc """
  Refuses `requested_tier: :hint` outside `mode: :enforce`, returning the
  intent unchanged otherwise.

  ADR-0088 decision 2, and the whole reason this is a per-intent field rather
  than a per-request header: waiving the floor while every strategy sits in
  shadow dispatches declared order with nothing consulted and no floor to
  stop it, which re-creates the 1,049-request downgrade ADR-0083 fixed. An
  operator can see a boot failure. They could not see that.

  It takes any map carrying `:name`, `:requested_tier` and `:mode` rather
  than only a built intent, because `Ixway.Operator.GatewayConfig` has to
  refuse the same pair in the stored topology document *before* one exists
  (ADR-0090 decision 5). Two copies of this rule is exactly how the file and
  the document come to disagree about what an operator may save.
  """
  @spec validate_requested_tier!(intent) :: intent when intent: t() | map()
  def validate_requested_tier!(%{requested_tier: :hint, mode: :enforce} = intent), do: intent

  def validate_requested_tier!(%{requested_tier: :hint} = intent) do
    raise ArgumentError,
          "intent #{intent.name}: requested_tier :hint requires mode :enforce, " <>
            "got mode #{inspect(intent.mode)}"
  end

  def validate_requested_tier!(%{requested_tier: :floor} = intent), do: intent

  def validate_requested_tier!(intent) do
    raise ArgumentError,
          "intent #{intent.name}: requested_tier must be one of #{inspect(@requested_tiers)}"
  end

  @doc "The strategy an intent gets when it declares none: the declared order itself."
  @spec default_strategy() :: {module(), keyword()}
  def default_strategy, do: {Ixway.Gateway.Routing.Declared, []}

  # Fail-closed at boot like every other routing constraint: a strategy that
  # cannot rank is a misconfiguration, not a request-time fallback. The
  # request-time fallback exists for a strategy that ranks *badly*.
  defp validate_strategy!(%__MODULE__{strategy: {module, opts}} = intent)
       when is_atom(module) and is_list(opts) do
    if Code.ensure_loaded?(module) and function_exported?(module, :rank, 3) do
      validate_strategy_opts!(intent, module, opts)
      |> validate_cache_shadow_mode!()
    else
      raise ArgumentError,
            "intent #{intent.name}: strategy #{inspect(module)} does not export rank/3"
    end
  end

  defp validate_strategy!(intent) do
    raise ArgumentError,
          "intent #{intent.name}: strategy must be {module, opts}, got #{inspect(intent.strategy)}"
  end

  # A strategy states what its own opts mean, so it is the only thing that can
  # check them. Optional: a strategy with no tunables exports nothing and this
  # is a no-op for it.
  defp validate_strategy_opts!(intent, module, opts) do
    if function_exported?(module, :validate_opts, 1) do
      case module.validate_opts(opts) do
        :ok ->
          intent

        {:error, message} ->
          raise ArgumentError,
                "intent #{intent.name}: strategy #{inspect(module)} rejected its options: #{message}"
      end
    else
      intent
    end
  end

  # After `Fallback.validate!/1`, so the primary targets are well defined: a
  # strategy whose opts name targets checks them against the pool it will
  # actually be handed, which never holds a reserve.
  defp validate_strategy_targets!(%__MODULE__{strategy: {module, opts}} = intent) do
    if function_exported?(module, :validate_targets, 2) do
      case module.validate_targets(Fallback.primary_targets(intent), opts) do
        :ok ->
          intent

        {:error, message} ->
          raise ArgumentError,
                "intent #{intent.name}: strategy #{inspect(module)} rejected its options: #{message}"
      end
    else
      intent
    end
  end

  @doc "The intent's declared latency SLO, if any."
  @spec slo_ms(t()) :: pos_integer() | nil
  def slo_ms(%__MODULE__{latency: :interactive}), do: @interactive_slo_ms
  def slo_ms(%__MODULE__{latency: :batch}), do: nil
  def slo_ms(%__MODULE__{latency: ms}) when is_integer(ms) and ms > 0, do: ms
  def slo_ms(%__MODULE__{}), do: nil

  @doc "Parses the request-header override vocabulary, failing closed on invalid hard constraints."
  @spec parse_headers(%{optional(String.t()) => String.t()}) ::
          {:ok, constraints()} | {:error, {:invalid_intent_header, String.t()}}
  def parse_headers(headers) when is_map(headers) do
    with {:ok, capability} <-
           enum_header(headers, "x-ixway-capability", @capability_classes),
         {:ok, residency} <- enum_header(headers, "x-ixway-residency", [:any, :local_only]),
         {:ok, slo_ms} <- positive_integer_header(headers, "x-ixway-latency-slo-ms"),
         {:ok, max_cost} <- decimal_header(headers, "x-ixway-max-cost-per-mtok"),
         {:ok, required} <- required_capabilities(headers) do
      {:ok,
       %{
         capability: capability,
         residency: residency,
         slo_ms: slo_ms,
         max_cost_per_mtok: max_cost,
         required_capabilities: required
       }}
    end
  end

  @doc """
  Merges header overrides — and, under a key default, the requested model's
  own declared class — with an intent's declared constraints.

  `requested_class` is a **floor** (ADR-0083): a key default may raise the
  tier the client asked for, never route below it. It is passed only on the
  key-default path, so `capability_source` appears exactly where an operator
  imposed an intent on a model the client named, and nowhere else.

  Under `requested_tier: :hint` (ADR-0088) it is not a floor and is not
  merged at all: the class is recorded, the intent's own capability stands,
  and the pool reaches the strategy whole. That waiver is here rather than
  in the plug because this is the only place a requested class becomes
  `constraints.capability`.
  """
  @spec constraints(t(), constraints(), [atom()], capability_class() | nil) :: constraints()
  def constraints(intent, overrides, inferred_required, requested_class \\ nil)

  def constraints(%__MODULE__{} = intent, overrides, inferred_required, nil) do
    %{
      capability: stricter_class(overrides.capability, intent.capability),
      residency:
        if(:local_only in [overrides.residency, intent.residency], do: :local_only, else: :any),
      slo_ms: minimum(overrides.slo_ms, slo_ms(intent)),
      max_cost_per_mtok: minimum_cost(overrides.max_cost_per_mtok, intent.max_cost_per_mtok),
      required_capabilities: Enum.uniq(inferred_required ++ overrides.required_capabilities)
    }
  end

  # ADR-0088 decision 1: recorded, never merged. Only the default-intent path
  # reaches here with a class at all, which is the only path the floor was
  # ever on — a client naming an intent as its model asked for the pool, not
  # for a tier.
  def constraints(
        %__MODULE__{requested_tier: :hint} = intent,
        overrides,
        inferred_required,
        requested_class
      )
      when requested_class in @capability_classes do
    intent
    |> constraints(overrides, inferred_required, nil)
    |> Map.merge(%{
      capability_source: hint_source(overrides.capability),
      requested_tier: :hint,
      requested_class: requested_class
    })
  end

  def constraints(%__MODULE__{} = intent, overrides, inferred_required, requested_class)
      when requested_class in @capability_classes do
    declared = constraints(intent, overrides, inferred_required, nil)

    {capability, source} =
      capability_floor(declared.capability, overrides.capability, requested_class)

    %{declared | capability: capability} |> Map.put(:capability_source, source)
  end

  # The header keeps the meaning it already had: `constraints/4` merges it with
  # the intent's class through `stricter_class/2`, so it can only *raise* that
  # class, never lower it, and the result is the base the floor then applies
  # over.
  # `@capability_classes` is in class order for this — the vocabulary's
  # authority is `Ixway.Gateway.Capability.class_order/0`, and this list is
  # the same order kept locally so the client contract does not depend on the
  # ETS table to validate itself.
  defp capability_floor(declared, header, requested) do
    cond do
      class_rank(requested) > class_rank(declared) -> {requested, :requested_model}
      header != nil -> {declared, :header}
      true -> {declared, :intent}
    end
  end

  # ADR-0088 decision 3: `capability_source` keeps its ADR-0083 meaning, so a
  # header that was sent is still the source named.
  # What can never be the source under `:hint` is `:requested_model` — that
  # value claims a floor, and no floor was supplied.
  #
  # Deliberately not `capability_floor/3` with a nil requested class:
  # `class_rank(nil)` is nil, and under Elixir's term ordering `nil > 0` is
  # true, so a nil would win the comparison and name a floor nobody set.
  defp hint_source(nil), do: :intent
  defp hint_source(_header), do: :header

  defp class_rank(class), do: Enum.find_index(@capability_classes, &(&1 == class))

  defp intent_name?("ixway/" <> suffix), do: suffix != ""
  defp intent_name?("claude-ixway-" <> suffix), do: suffix != ""
  defp intent_name?(_name), do: false

  defp validate_name!(name, nil) do
    unless intent_name?(name) do
      raise ArgumentError,
            "intent name must start with ixway/ or claude-ixway-, got #{inspect(name)}"
    end
  end

  defp validate_name!(name, namespace) do
    unless project_name?(name, namespace <> "/") do
      raise ArgumentError,
            "a project profile's name must start with #{namespace}/, got #{inspect(name)}"
    end
  end

  defp project_name?(name, prefix),
    do: String.starts_with?(name, prefix) and byte_size(name) > byte_size(prefix)

  defp normalize_cost(%{max_cost_per_mtok: nil} = config), do: config

  defp normalize_cost(%{max_cost_per_mtok: %Decimal{}} = config), do: config

  defp normalize_cost(%{max_cost_per_mtok: value} = config) do
    case Decimal.cast(value) do
      {:ok, decimal} ->
        if Decimal.compare(decimal, 0) == :gt do
          %{config | max_cost_per_mtok: decimal}
        else
          raise ArgumentError, "intent max_cost_per_mtok must be positive"
        end

      _ ->
        raise ArgumentError, "intent max_cost_per_mtok must be positive"
    end
  end

  defp normalize_cost(config), do: config

  defp validate_latency!(%__MODULE__{latency: latency} = intent)
       when latency in [nil, :interactive, :batch],
       do: intent

  defp validate_latency!(%__MODULE__{latency: latency} = intent)
       when is_integer(latency) and latency > 0,
       do: intent

  defp validate_latency!(intent) do
    raise ArgumentError,
          "intent #{intent.name}: latency must be :interactive, :batch, or positive milliseconds"
  end

  defp enum_header(headers, name, allowed) do
    case Map.get(headers, name) do
      nil -> {:ok, nil}
      value when is_binary(value) -> parse_enum(value, name, allowed)
      _ -> invalid(name)
    end
  end

  defp parse_enum(value, name, allowed) do
    atom = Enum.find(allowed, &(Atom.to_string(&1) == value))
    if atom, do: {:ok, atom}, else: invalid(name)
  end

  defp positive_integer_header(headers, name) do
    case Map.get(headers, name) do
      nil -> {:ok, nil}
      value when is_binary(value) -> parse_positive_integer(value, name)
      _ -> invalid(name)
    end
  end

  defp parse_positive_integer(value, name) do
    case Integer.parse(value) do
      {integer, ""} when integer > 0 -> {:ok, integer}
      _ -> invalid(name)
    end
  end

  defp decimal_header(headers, name) do
    case Map.get(headers, name) do
      nil ->
        {:ok, nil}

      value when is_binary(value) ->
        parse_decimal(value, name)

      _ ->
        invalid(name)
    end
  end

  defp parse_decimal(value, name) do
    case Decimal.cast(value) do
      {:ok, decimal} ->
        if Decimal.compare(decimal, 0) == :gt, do: {:ok, decimal}, else: invalid(name)

      _ ->
        invalid(name)
    end
  end

  defp required_capabilities(headers) do
    name = "x-ixway-required-capabilities"

    case Map.get(headers, name) do
      nil ->
        {:ok, []}

      value when is_binary(value) ->
        parsed =
          value
          |> String.split(",", trim: true)
          |> Enum.map(&String.trim/1)
          |> Enum.map(fn item -> Enum.find(@request_capabilities, &(to_string(&1) == item)) end)

        if Enum.any?(parsed, &is_nil/1), do: invalid(name), else: {:ok, Enum.uniq(parsed)}

      _ ->
        invalid(name)
    end
  end

  defp stricter_class(nil, declared), do: declared

  defp stricter_class(requested, declared) do
    Enum.max_by(
      [requested, declared],
      &Enum.find_index(@capability_classes, fn item -> item == &1 end)
    )
  end

  defp minimum(nil, right), do: right
  defp minimum(left, nil), do: left
  defp minimum(left, right), do: min(left, right)
  defp minimum_cost(nil, right), do: right
  defp minimum_cost(left, nil), do: left
  defp minimum_cost(left, right), do: Decimal.min(left, right)

  defp invalid(name), do: {:error, {:invalid_intent_header, name}}
end
