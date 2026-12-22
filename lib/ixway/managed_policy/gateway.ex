defmodule Ixway.ManagedPolicy.Gateway do
  @moduledoc """
  Which fields of the gateway documents a managed customer owns (ADR-0252
  decisions 3 and 4).

  `gateway.topology` and `routing.system_one.profiles` are customer-owned on
  a managed installation, but not every value in them is. A customer adds
  backends of any provider type this build ships, with their models,
  transport and credentials, and builds routing profiles with any shipped
  strategy. What stays the host's:

    * **executable module references**: a strategy module that is not on
      `shipped_strategies/0`, and a strategy's `client` option, which names a
      module;
    * **host credentials**: an `env` reference reads the host's environment,
      and `auth: provider` signs with whatever key the host's provider
      library finds there. A customer credential is a stored secret
      (ADR-0232 decision 6);
    * **host infrastructure**: a backend's `telemetry` (the engine poller
      contacts it) and its `resource_group`/`replica_group` (capacity domains
      the host's `routing.dispatch` declares);
    * **a backend's `forwarding`** (`Ixway.Gateway.Forwarding`): the host's
      deny defaults keep tenant-steering headers and query strings off its
      credential, so a customer cannot declare their own;
    * **a destination that fails `Ixway.EgressGuard`**: a backend's
      `base_url`, a URL inside its `provider_options`, and a System One
      `endpoint` judge's `base_url`.

  A field that still holds the host's own value passes: `baseline/1` is the
  host's document, so a customer who saves a topology carrying a backend the
  host seeded keeps it unchanged. Entities are matched by backend `id`,
  intent `name` and judge profile name.

  `refusals/4` is the persistence boundary's check (`Settings.persist/4`, so
  raw context calls and forged events alike). With `:resolve` it resolves
  each customer URL now; with `:static` it applies only what needs no lookup,
  which is what a read of a stored value runs. `admit/2` is the topology
  import's: it keeps the customer-owned fields and reports the rest.
  """

  alias Ixway.EgressGuard
  alias Ixway.Gateway.Routing.Catalog
  alias Ixway.ManagedPolicy
  alias Ixway.Operator.{GatewayConfig, ProviderAuth, Secrets}
  alias Ixway.Routing.Intelligence.Config, as: JudgeConfig

  @topology "gateway.topology"
  @judges "routing.system_one.profiles"

  @infrastructure ~w(telemetry resource_group resource_authority replica_group)

  # Every top-level topology field, classified (ADR-0252 decision 3).
  # `:checked` fields are customer-owned with the per-field check below;
  # `:customer` ones carry nothing the host owns. `baseline` is the
  # customer's savings comparison, which Finance writes field by field under
  # `configure_pricing`. A field not named here is the host's: it must keep
  # the host's value. `ManagedPolicyGatewayTest` holds this map to
  # `GatewayConfig.top_level_fields/0`.
  @topology_fields %{
    "backends" => :checked,
    "subscription_owners" => :customer,
    "intents" => :checked,
    "aliases" => :customer,
    "catalog_defaults" => :customer,
    "declared_capabilities" => :customer,
    "model_cards" => :customer,
    "intent_mappings" => :customer,
    "policies" => :customer,
    "default_policy" => :customer,
    "holdout" => :customer,
    "baseline" => :customer
  }

  @type check :: :resolve | :static

  @doc """
  The strategy modules a managed customer may name: every strategy
  `Ixway.Gateway.Routing.Catalog` ships, the same list the routing editor
  draws its cards from. `ManagedPolicyGatewayTest` holds it to the modules
  under `Ixway.Gateway.Routing` that export `rank/3`, so a new strategy is a
  decision in the catalog, not an accident.
  """
  @spec shipped_strategies() :: [module()]
  def shipped_strategies, do: Enum.sort(Catalog.strategies())

  @doc "The backend provider types a managed customer may name: the reviewed provider inventory."
  @spec shipped_providers() :: [String.t()]
  def shipped_providers, do: ProviderAuth.reviewed_providers() |> Enum.uniq() |> Enum.sort()

  @doc "Who owns a top-level topology field on a managed installation; unclassified is the host's."
  @spec topology_field_owner(field :: String.t()) :: :checked | :customer | :deployment
  def topology_field_owner(field), do: Map.get(@topology_fields, field, :deployment)

  @doc "The classified top-level topology fields."
  @spec topology_fields() :: %{String.t() => :checked | :customer}
  def topology_fields, do: @topology_fields

  @doc "The documents this module checks field by field."
  @spec documents() :: [String.t()]
  def documents, do: [@topology, @judges]

  @doc "The host's own document: its managed default, or for the topology its boot configuration."
  @spec baseline(key :: String.t()) :: map()
  def baseline(@topology) do
    case ManagedPolicy.setting_default(@topology, %{}) do
      empty when empty == %{} -> GatewayConfig.configured_document()
      document -> document
    end
  end

  def baseline(@judges), do: ManagedPolicy.setting_default(@judges, %{})

  @doc """
  Every value in `document` a managed customer may not write, as sentences
  that name the entity and field. `[]` means the write may proceed.
  """
  @spec refusals(key :: String.t(), document :: map(), baseline :: map(), check :: check()) ::
          [String.t()]
  def refusals(@topology, document, baseline, check) do
    backends = index(baseline, "backends", "id")
    intents = index(baseline, "intents", "name")

    backend_refusals =
      for backend <- list(document, "backends"),
          {field, reason} <- backend(backend, Map.get(backends, backend["id"], %{}), check),
          do: "backend #{backend["id"]}: #{field} #{reason}"

    intent_refusals =
      for intent <- list(document, "intents"),
          {field, reason} <- intent(intent, Map.get(intents, intent["name"], %{})),
          do: "routing profile #{intent["name"]}: #{field} #{reason}"

    unclassified =
      for {field, value} <- document,
          topology_field_owner(field) == :deployment,
          Map.get(baseline, field) != value,
          do: "#{field} is the host's"

    unclassified ++ backend_refusals ++ intent_refusals
  end

  def refusals(@judges, profiles, baseline, check) when is_map(profiles) do
    for {name, profile} <- profiles,
        is_map(profile),
        {field, reason} <- judge(profile, Map.get(baseline, name, %{}), check),
        do: "judge #{name}: #{field} #{reason}"
  end

  def refusals(_key, _document, _baseline, _check), do: []

  @doc """
  The topology with every refused field reverted to the host's value, or
  removed when the host has none, and the refusals. A backend whose provider
  type is not shipped is removed whole, with the targets, capability
  declarations and model cards that named it.
  """
  @spec admit(document :: map(), baseline :: map()) :: {map(), [String.t()]}
  def admit(document, baseline) do
    refused = refusals(@topology, document, baseline, :resolve)
    backends = index(baseline, "backends", "id")
    intents = index(baseline, "intents", "name")

    pairs =
      for backend <- list(document, "backends"),
          do: {backend, admit_backend(backend, Map.get(backends, backend["id"], %{}))}

    kept = for {_backend, admitted} <- pairs, admitted != :drop, do: admitted
    dropped_ids = for {backend, :drop} <- pairs, do: backend["id"]

    admitted =
      document
      |> Map.put("backends", kept)
      |> Map.put(
        "intents",
        Enum.map(list(document, "intents"), &admit_intent(&1, Map.get(intents, &1["name"], %{})))
      )
      |> drop_backend_references(dropped_ids)

    {admitted, refused}
  end

  @doc "The hosts the host's own documents name: never re-checked at connection time."
  @spec deployment_hosts() :: MapSet.t(String.t())
  def deployment_hosts do
    topology = baseline(@topology)
    configured = GatewayConfig.configured_document()

    urls =
      Enum.map(list(topology, "backends") ++ list(configured, "backends"), & &1["base_url"]) ++
        Enum.map(Map.values(baseline(@judges)), &judge_url/1)

    hosts(urls)
  end

  @doc "The names in `urls` as `Ixway.EgressGuard` compares them: lowercase, no trailing dot."
  @spec hosts(urls :: [term()]) :: MapSet.t(String.t())
  def hosts(urls) do
    for url when is_binary(url) <- urls,
        %URI{host: host} when is_binary(host) and host != "" <- [URI.parse(url)],
        into: MapSet.new(),
        do: normalize_host(host)
  end

  @doc false
  @spec normalize_host(host :: String.Chars.t()) :: String.t()
  def normalize_host(host),
    do: host |> to_string() |> String.downcase() |> String.trim_trailing(".")

  @doc false
  @spec judge_url(profile :: map()) :: String.t() | nil
  def judge_url(%{"provider" => "endpoint", "base_url" => url}), do: url
  def judge_url(_profile), do: nil

  # --- backends --------------------------------------------------------------

  defp backend(backend, base, check) when is_map(backend) do
    [
      backend_binding(backend, base, check),
      check_field(backend, base, "provider", &provider/1),
      check_field(backend, base, "transport_provider", &provider/1),
      check_field(backend, base, "base_url", &url(&1, check)),
      check_field(backend, base, "auth", &auth(&1, check)),
      check_field(backend, base, "provider_options", &provider_options(&1, check)),
      check_field(backend, base, "forwarding", &forwarding/1),
      credentials(backend, base, check)
      | Enum.map(
          @infrastructure,
          &check_field(backend, base, &1, fn value -> infrastructure(value) end)
        )
    ]
    |> List.flatten()
  end

  defp backend(_backend, _base, _check), do: []

  defp credentials(backend, base, check) do
    previous = index(base, "credentials", "id")

    for credential <- list(backend, "credentials"),
        is_map(credential),
        {_field, reason} <-
          List.wrap(
            check_field(
              credential,
              Map.get(previous, credential["id"], %{}),
              "auth",
              &auth(&1, check)
            )
          ),
        do: {"credential #{credential["id"]}", reason}
  end

  defp admit_backend(backend, base) when is_map(backend) do
    cond do
      base != %{} and backend_binding(backend, base, :resolve) != [] ->
        base

      check_field(backend, base, "provider", &provider/1) != [] or
          check_field(backend, base, "transport_provider", &provider/1) != [] ->
        :drop

      true ->
        fields = ["base_url", "auth", "provider_options", "forwarding" | @infrastructure]

        admitted = Enum.reduce(fields, backend, &admit_field(&2, base, &1))
        previous = index(base, "credentials", "id")
        Map.update(admitted, "credentials", [], &admitted_credentials(&1, previous))
    end
  end

  defp admit_backend(backend, _base), do: backend

  defp admit_field(backend, base, field) do
    validator =
      case field do
        "base_url" -> &url(&1, :resolve)
        "auth" -> &auth(&1, :resolve)
        "provider_options" -> &provider_options(&1, :resolve)
        "forwarding" -> &forwarding/1
        _infrastructure -> &infrastructure/1
      end

    if check_field(backend, base, field, validator) == [],
      do: backend,
      else: revert(backend, base, field)
  end

  defp admitted_credentials(credentials, previous) do
    Enum.filter(List.wrap(credentials), fn credential ->
      check_field(
        credential,
        Map.get(previous, credential["id"], %{}),
        "auth",
        &auth(&1, :resolve)
      ) == []
    end)
  end

  defp drop_backend_references(document, []), do: document

  defp drop_backend_references(document, ids) do
    unnamed = fn entry -> entry["backend"] not in ids end

    document
    |> update_routes("aliases", unnamed)
    |> update_routes("intents", unnamed)
    |> Map.update("declared_capabilities", [], &Enum.filter(List.wrap(&1), unnamed))
    |> Map.update("model_cards", [], &Enum.filter(List.wrap(&1), unnamed))
    |> Map.update("subscription_owners", %{}, &drop_owners(&1, ids))
  end

  defp drop_owners(owners, ids) when is_map(owners), do: Map.drop(owners, ids)
  defp drop_owners(invalid, _ids), do: invalid

  defp update_routes(document, kind, keep) do
    case Map.fetch(document, kind) do
      {:ok, routes} when is_list(routes) ->
        Map.put(
          document,
          kind,
          Enum.map(routes, &Map.update(&1, "targets", [], fn ts -> Enum.filter(ts, keep) end))
        )

      _absent ->
        document
    end
  end

  defp provider(nil), do: :ok

  defp provider(name) do
    if name in shipped_providers(),
      do: :ok,
      else: {:error, "names a provider type this installation does not ship"}
  end

  defp auth(value, _check) when value in [nil, "none", "client_passthrough"], do: :ok

  # Match the effective parser's precedence, including malformed legacy maps
  # carrying both keys. A secret spelling cannot disguise an env reference.
  defp auth(%{"env" => _}, _check),
    do: {:error, "reads a host environment variable; choose a stored provider secret"}

  defp auth(%{"secret" => name}, check), do: customer_secret(name, check)

  defp auth("provider", _check),
    do: {:error, "uses the host's provider credentials; choose a stored secret"}

  defp auth(_other, _check), do: {:error, "is not a credential this installation accepts"}

  defp customer_secret(name, check) when is_binary(name) do
    allowed =
      case check do
        :resolve -> Secrets.provider_reference_current?(name)
        :static -> Secrets.provider_reference?(name)
      end

    if allowed, do: :ok, else: {:error, "is not a customer provider secret"}
  end

  defp customer_secret(_name, _check), do: {:error, "is not a customer provider secret"}

  defp provider_options(options, check) when is_map(options) or is_list(options) do
    values = nested_values(options)

    cond do
      host_provider_options?(options) ->
        {:error, "reads host environment or authentication files"}

      Enum.any?(values, &(url?(&1) and url(&1, check) != :ok)) ->
        {:error, "names a destination that is not a public HTTPS address"}

      true ->
        :ok
    end
  end

  defp provider_options(nil, _check), do: :ok
  defp provider_options(_other, _check), do: :ok

  @doc false
  @spec host_provider_options?(options :: term()) :: boolean()
  def host_provider_options?(%{"$env" => _}), do: true
  def host_provider_options?({:env, _}), do: true

  def host_provider_options?({key, value}) do
    key in [
      :oauth_file,
      :auth_file,
      :service_account_json,
      "oauth_file",
      "auth_file",
      "service_account_json"
    ] or
      (key in [:auth_mode, "auth_mode"] and value in [:oauth, "oauth"]) or
      (key in [:github_copilot_auth, "github_copilot_auth"] and
         value in [:gh, :auto, "gh", "auto"]) or
      host_provider_options?(value)
  end

  def host_provider_options?(options) when is_map(options),
    do: Enum.any?(options, &host_provider_options?/1)

  def host_provider_options?(options) when is_list(options),
    do: Enum.any?(options, &host_provider_options?/1)

  def host_provider_options?(_value), do: false

  defp nested_values(%{"$env" => _} = value), do: [{:env, value}]

  defp nested_values(value) when is_map(value),
    do: Enum.flat_map(Map.values(value), &nested_values/1)

  defp nested_values(value) when is_list(value), do: Enum.flat_map(value, &nested_values/1)
  defp nested_values(value), do: [value]

  defp url?(value) when is_binary(value), do: String.match?(value, ~r/\A[a-z][a-z0-9+.-]*:\/\//i)
  defp url?(_value), do: false

  defp forwarding(nil), do: :ok
  defp forwarding(_value), do: {:error, "is the host's forwarding policy"}

  defp infrastructure(nil), do: :ok
  defp infrastructure(_value), do: {:error, "is the host's infrastructure"}

  # --- routing profiles ------------------------------------------------------

  defp intent(intent, base) when is_map(intent),
    do: List.wrap(check_field(intent, base, "strategy", &strategy/1))

  defp intent(_intent, _base), do: []

  defp admit_intent(intent, base) when is_map(intent) do
    if intent(intent, base) == [], do: intent, else: revert(intent, base, "strategy")
  end

  defp admit_intent(intent, _base), do: intent

  defp strategy(nil), do: :ok

  defp strategy(%{"module" => module} = value) when is_binary(module) do
    qualified = if String.starts_with?(module, "Elixir."), do: module, else: "Elixir." <> module
    opts = Map.get(value, "opts", %{})

    cond do
      qualified not in Enum.map(shipped_strategies(), &Atom.to_string/1) ->
        {:error, "names a strategy module this installation does not ship"}

      is_map(opts) and Map.has_key?(opts, "client") ->
        {:error, "client names a module, which is the host's to choose"}

      true ->
        :ok
    end
  end

  defp strategy(_value), do: {:error, "is not a strategy this installation accepts"}

  # --- System One judges -----------------------------------------------------

  defp judge(profile, base, check) do
    case JudgeConfig.profile(profile) do
      {:ok, profile} -> checked_judge(profile, normalized_judge(base), check)
      _ -> [{"profile", "is invalid"}]
    end
  end

  defp checked_judge(profile, base, check) do
    [
      check_field(profile, base, "resource_key", &infrastructure/1),
      check_field(profile, base, "return_meta", fn value ->
        if value in [nil, false], do: :ok, else: {:error, "is enabled only by the resource owner"}
      end),
      if(judge_credential(profile["credential"], check) != :ok and profile != base,
        do: {"credential", "is bound to the host's unchanged judge"},
        else: []
      ),
      check_field(profile, base, "credential", &judge_credential(&1, check)),
      check_field(profile, base, "base_url", fn value ->
        if profile["provider"] == "endpoint", do: url(value, check), else: :ok
      end)
    ]
    |> List.flatten()
  end

  defp judge_credential(nil, _check), do: :ok
  defp judge_credential(%{"secret" => name}, check), do: customer_secret(name, check)

  defp judge_credential(%{"env" => _}, _check),
    do: {:error, "reads a host environment variable; choose a stored secret"}

  defp judge_credential(_other, _check),
    do: {:error, "is not a credential this installation accepts"}

  defp normalized_judge(base) when base == %{}, do: %{}

  defp normalized_judge(base) do
    case JudgeConfig.profile(base) do
      {:ok, profile} -> profile
      _ -> %{}
    end
  end

  # Retaining host credential authority retains its entire destination and
  # transport binding. Field-by-field equality alone permits retargeting it.
  defp backend_binding(backend, base, check) do
    host =
      auth(backend["auth"], check) != :ok or
        host_provider_options?(backend["provider_options"]) or
        Enum.any?(list(backend, "credentials"), &(auth(&1["auth"], check) != :ok))

    if host and (base == %{} or normalized_backend(backend) != normalized_backend(base)),
      do: {"credentials", "are bound to the host's unchanged backend"},
      else: []
  end

  # A label is presentation only, so renaming a host backend keeps its binding.
  defp normalized_backend(backend),
    do: backend |> GatewayConfig.runtime_backend!() |> Map.delete(:label)

  @doc false
  @spec bind_backend(backend :: map(), construct :: (map() -> map())) :: map()
  def bind_backend(backend, construct) do
    trusted = ManagedPolicy.managed?() and trusted_backend?(backend, construct)
    Map.put(backend, :credential_binding, if(trusted, do: backend_identity(backend)))
  end

  defp trusted_backend?(backend, construct) do
    case Enum.find(list(baseline(@topology), "backends"), &(&1["id"] == backend.id)) do
      nil -> false
      base -> backend_identity(construct.(baseline_source(base))) == backend_identity(backend)
    end
  end

  defp baseline_source(base) do
    source =
      if base in list(GatewayConfig.configured_document(), "backends") do
        GatewayConfig.configured()
        |> Keyword.get(:backends, [])
        |> Enum.find(&(Map.get(&1, :id) == base["id"]))
      end

    source || GatewayConfig.runtime_backend!(base)
  end

  @doc false
  @spec host_backend?(backend :: map()) :: boolean()
  def host_backend?(backend) do
    case Map.get(backend, :credential_binding) do
      binding when is_binary(binding) -> binding == backend_identity(backend)
      _ -> false
    end
  end

  defp backend_identity(backend) do
    backend
    |> Map.drop([:__struct__, :credential_binding, :served_models, :label])
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
  end

  @doc false
  @spec host_judge?(profile :: map()) :: boolean()
  def host_judge?(profile) do
    normalized = normalized_judge(profile)

    normalized != %{} and
      Enum.any?(Map.values(baseline(@judges)), &(normalized_judge(&1) == normalized))
  end

  # --- shared ----------------------------------------------------------------

  defp url(nil, _check), do: :ok

  defp url(value, :resolve), do: url_result(EgressGuard.check_url(value))
  defp url(value, :static), do: url_result(EgressGuard.check_url_static(value))

  defp url_result(:ok), do: :ok
  defp url_result({:error, reason}), do: {:error, "is refused: " <> reason}

  # The host's own value always passes; anything else must pass `fun`.
  defp check_field(entity, base, field, fun) do
    value = Map.get(entity, field)

    cond do
      Map.has_key?(base, field) and Map.get(base, field) == value -> []
      not Map.has_key?(entity, field) -> []
      true -> field_result(field, fun.(value))
    end
  end

  defp field_result(_field, :ok), do: []
  defp field_result(field, {:error, reason}), do: [{field, reason}]

  defp revert(entity, base, field) do
    case Map.fetch(base, field) do
      {:ok, value} -> Map.put(entity, field, value)
      :error -> Map.delete(entity, field)
    end
  end

  defp index(document, kind, key) do
    for entry <- list(document, kind), is_map(entry), into: %{}, do: {entry[key], entry}
  end

  defp list(document, kind) when is_map(document) do
    case Map.get(document, kind) do
      entries when is_list(entries) -> entries
      _absent -> []
    end
  end

  defp list(_document, _kind), do: []
end
