defmodule Ixway.Operator.Settings do
  alias Ixway.Billing.Authority
  alias Ixway.Economics.Tariffs
  alias Ixway.Efficiency.Purge
  alias Ixway.Intelligence.{Assignments, Connections}
  alias Ixway.MCP.Tokens
  alias Ixway.Observe.Extract.DecisionConfig

  @moduledoc """
  Audited operator settings with environment > store > default precedence.

  Only declared application settings are accepted. Bootstrap infrastructure
  (database, endpoint, cluster identity, and the encryption root) remains
  environment-owned; an unknown key is an error rather than an invitation to
  persist arbitrary configuration.
  """

  require Logger
  import Ecto.Query

  alias Ixway.Operator.{
    AIBOMDeclarations,
    CredentialDestination,
    GatewayConfig,
    MailerConfig,
    Setting,
    SettingChange,
    SettingsCache
  }

  alias Ixway.Operator.{SettingControl, SettingPresentation}
  alias Ixway.Operator.Settings.{Catalogue, SecurityKeys}
  alias Ixway.PlatformAnalytics.Policy, as: UsagePolicy
  alias Ixway.Repo
  alias Ixway.Routing.Config, as: RoutingConfig
  alias Ixway.Shape.Quality

  # Shortest security audit retention an administrator may set, in days.
  @audit_retention_floor_days 30
  @browser_session_idle_key SecurityKeys.browser_session_idle_key()
  @browser_session_idle_presets [15, 30, 60, 120, 240]
  @control_mcp_oauth_key SecurityKeys.control_mcp_oauth_key()

  @topic "ixway:operator:settings"

  @doc "The shortest accepted `audit.retention_days`."
  @spec audit_retention_floor_days() :: pos_integer()
  def audit_retention_floor_days, do: @audit_retention_floor_days

  @typedoc """
  One setting as it resolves.

  `source` is the layer that supplied `value`, always — a rejected
  environment variable does not change which layer won, it only removes
  itself from the running, so a caller that keys on `:default` still sees
  `:default`.

  `invalid` is present only when the environment layer was rejected: the
  variable is set to something this setting cannot read, so the layer below
  it applied and this says which variable, what it held, and why, for a
  surface to name. Never an exception — `Ixway.Shape.enabled?/0` resolves
  `shaping.enabled` on the request path, outside the fail-open task, and a
  raise there is a 500 on every proxied request whether or not shaping would
  have touched it.

  `reason` is a sentence, not a term: this map is serialized straight to
  JSON by `GET /api/admin/settings`, and a tuple there is a 500 on the other
  surface an operator would open.
  """
  @type invalid_environment :: %{env: String.t(), raw: String.t(), reason: String.t()}

  @type resolved :: %{
          :key => String.t(),
          :value => term(),
          :source => :environment | :store | :default,
          optional(:catalogue) => GatewayConfig.catalogue_status(),
          optional(:invalid) => invalid_environment()
        }

  @doc "Returns the declared setting keys in sorted order."
  @spec keys() :: [String.t()]
  def keys, do: Catalogue.definitions() |> Map.keys() |> Enum.sort()

  @doc """
  Every environment variable this layer reads, sorted.

  Exists for `test/test_helper.exs`, which deletes all of them before the
  application boots. The environment layer outranks everything below it by
  design, and that design silently outranks the suite's seams too: a shell
  carrying `IXWAY_EXTRACT_BACKEND` made `Backend.HTTP.config/0` overlay the
  `Ixway.ExtractStubBackend` every extraction test installs, and 104 tests
  went red with `{:snooze, 60}` for a reason no failure message named. A
  variable set in the developer's shell is not an input to the suite, and
  scrubbing beats teaching every test module to defend itself. Tests that
  *are* about this layer set what they need with `System.put_env/2`.
  """
  @spec environment_variables() :: [String.t()]
  def environment_variables do
    for({_key, %{env: env}} <- Catalogue.definitions(), is_binary(env), do: env) |> Enum.sort()
  end

  @doc "UI-safe metadata for every declared application setting."
  @spec definitions() :: [map()]
  def definitions do
    Enum.map(keys(), fn key ->
      definition = Map.fetch!(Catalogue.definitions(), key)
      [group | _rest] = String.split(key, ".")
      {group_label, group_description} = Map.fetch!(Catalogue.presentation(), group)

      %{
        key: key,
        management_owner: Ixway.ManagedPolicy.setting_owner(key),
        managed_locked: Ixway.ManagedPolicy.setting_locked?(key),
        env: definition.env,
        type: public_type(definition.type),
        options: options(definition.type),
        control:
          SettingControl.fetch!(key, public_type(definition.type), options(definition.type)),
        apply: Map.get(definition, :apply, :immediate),
        label: key |> String.split(".") |> List.last() |> String.replace("_", " "),
        group: group,
        group_label: group_label,
        group_description: group_description
      }
      |> Map.merge(SettingPresentation.fetch!(key))
    end)
  end

  @doc """
  The default a setting declares in code, never this installation's value.

  `{:value, term}` is a literal default. `{:boot, fallback}` is read from boot
  configuration, which a deployment's runtime config may set (often from the
  same environment variable), so only the code's fallback is shown; `nil`
  where the code names none. `{:schedulers, divisor}` is the node's
  schedulers divided by `divisor`, at least 1.
  """
  @spec declared_default(key :: String.t()) ::
          {:value, term()}
          | {:boot, term()}
          | {:schedulers, pos_integer()}
          | :batch_provider_available
  def declared_default(key),
    do: Catalogue.definitions() |> Map.fetch!(key) |> Map.fetch!(:default) |> declared()

  defp declared({:config, _namespace, _key, {:schedulers_fraction, divisor}}),
    do: {:schedulers, divisor}

  defp declared({:config, _namespace, _key, fallback}), do: {:boot, fallback}
  defp declared({:config_json, _namespace, _key, fallback}), do: {:boot, fallback}
  defp declared({:nested_config, _namespace, _path, fallback}), do: {:boot, fallback}
  defp declared({:config_queue, _queue, fallback}), do: {:boot, fallback}
  defp declared({source}) when source in [:mailer_adapter, :mailer_from], do: {:boot, nil}
  defp declared(:batch_provider_available), do: :batch_provider_available
  defp declared(value), do: {:value, value}

  @doc "Whether the batch setting follows provider availability instead of an explicit operator or deployment choice."
  @spec automatic_batches?(setting :: %{:source => atom(), optional(atom()) => term()}) ::
          boolean()
  def automatic_batches?(%{source: :default}) do
    key = "routing.batches_enabled"

    not (Ixway.ManagedPolicy.setting_locked?(key) and
           is_boolean(Ixway.ManagedPolicy.setting_default(key, nil)))
  end

  def automatic_batches?(_setting), do: false

  @doc "Returns the currently effective value, raising only for a programmer-owned unknown key."
  @spec value!(String.t()) :: term()
  def value!(key) do
    {:ok, %{value: value}} = resolve(key)
    value
  end

  @doc "Resolve authoritative effective values off the gateway path, preserving environment precedence."
  @spec current_values(keys :: [String.t()]) :: %{String.t() => term()}
  def current_values(keys) when is_list(keys) do
    lookup = current_lookup(keys)
    Map.new(keys, fn key -> {key, current_resolution(key, lookup).value} end)
  end

  @doc "The authoritative setting and its effective source, for a transaction about to dispatch work."
  @spec current_resolution(key :: String.t()) :: resolved()
  def current_resolution(key), do: current_resolution(key, current_lookup([key]))

  defp current_resolution(key, lookup) do
    {:ok, resolved} = resolve_definition(key, Map.fetch!(Catalogue.definitions(), key), lookup)
    resolved
  end

  defp current_lookup(keys) do
    stored = Repo.all(from s in Setting, where: s.key in ^keys) |> Map.new(&{&1.key, &1.value})

    fn key ->
      case Map.fetch(stored, key) do
        {:ok, value} -> [{key, value}]
        :error -> []
      end
    end
  end

  @doc "Casts a browser/API scalar through the same type contract as stored and environment values."
  @spec cast(key :: String.t(), raw :: term()) ::
          {:ok, term()}
          | {:error,
             :unknown_setting
             | :invalid_value
             | {:expected_one_of, [String.t()]}
             | String.t()}
  def cast(key, raw) do
    with {:ok, definition} <- fetch_definition(key),
         {:ok, value} <- cast_input(raw, definition.type) do
      checked(value, definition.type)
    end
  end

  @doc "Validate deployment defaults before any managed consumer starts. Errors contain no values."
  @spec configure_deployment(mode :: :managed | :standalone) ::
          :ok | {:error, :invalid_managed_settings}
  def configure_deployment(:managed) do
    config = Application.get_env(:ixway, Ixway.ManagedPolicy, [])
    settings = Keyword.get(config, :settings, %{})

    with {:ok, normalized} <- validate_deployment(settings, map_size(Catalogue.definitions())) do
      Application.put_env(:ixway, Ixway.ManagedPolicy, Keyword.put(config, :settings, normalized))
    end
  end

  def configure_deployment(:standalone), do: :ok

  defp validate_deployment(settings, limit)
       when is_map(settings) and map_size(settings) <= limit do
    Enum.reduce_while(settings, {:ok, %{}}, fn {key, raw}, {:ok, acc} ->
      with true <- Ixway.ManagedPolicy.deployment_default?(key),
           {:ok, value} <- cast(key, raw) do
        {:cont, {:ok, Map.put(acc, key, value)}}
      else
        _ -> {:halt, {:error, :invalid_managed_settings}}
      end
    end)
  end

  defp validate_deployment(_, _limit), do: {:error, :invalid_managed_settings}

  @doc "The PubSub topic for published setting changes."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Resolves the effective value and source, including any rejected environment override."
  @spec resolve(String.t()) :: {:ok, resolved()} | {:error, :unknown_setting}
  def resolve(key) do
    with {:ok, definition} <- fetch_definition(key) do
      resolve_definition(key, definition)
    end
  end

  @doc "Resolves every declared setting in key order."
  @spec list() :: [resolved()]
  def list,
    do:
      Enum.map(keys(), fn key ->
        {:ok, setting} = resolve(key)
        setting
      end)

  @doc "The UI/API catalogue: validation metadata merged with each effective value."
  @spec catalog() :: [map()]
  def catalog do
    versions = revisions()

    Enum.map(definitions(), fn definition ->
      {:ok, resolved} = resolve(definition.key)

      definition
      |> Map.merge(resolved)
      |> Map.put(:revision, Map.get(versions, definition.key, 0))
      |> attach_catalogue_status(definition.key)
    end)
  end

  @typedoc """
  Why a write was refused. A string is a validator's own sentence (the
  topology names the field at fault), safe to show and to encode as JSON.
  """
  @type write_error ::
          :unknown_setting
          | :environment_locked
          | :invalid_value
          | :managed_pricing
          | :managed_setting
          | String.t()

  @doc "Validates and stores an internal edit, then publishes the effective setting."
  @spec put(key :: String.t(), value :: term(), actor_id :: binary() | nil, source :: String.t()) ::
          {:ok, resolved()} | {:error, write_error()}
  def put(key, value, actor_id \\ nil, source \\ "internal") do
    with {:ok, setting} <- persist(key, value, actor_id, source) do
      publish(setting)
      key |> resolve() |> attach_catalogue_status_result(key)
    end
  end

  # Validates and persists without publishing uncommitted state.
  @doc false
  @spec persist(String.t(), term(), binary() | nil, String.t()) ::
          {:ok, Setting.t()} | {:error, term()}
  def persist(key, value, actor_id, source) do
    with :ok <- Authority.setting_write(key),
         {:ok, definition} <- fetch_definition(key),
         :ok <- Ixway.ManagedPolicy.setting_write(key),
         :ok <- ensure_unlocked(definition),
         {:ok, value} <- checked(value, definition.type),
         :ok <- Ixway.ManagedPolicy.setting_value_write(key, value),
         :ok <- CredentialDestination.check_write(key, value) do
      Repo.transaction(fn ->
        lock_security_policy(key)
        lock_topology(key)
        lock_edit(key)
        ensure_mfa_editable!(key)
        bump_revision(key)
        old = Repo.get(Setting, key)
        ensure_connections_removable!(key, old, value)
        wrapped = %{"value" => value}

        setting =
          %Setting{}
          |> Setting.changeset(%{key: key, value: wrapped, updated_by_id: actor_id})
          |> Repo.insert!(
            on_conflict: [
              set: [value: wrapped, updated_by_id: actor_id, updated_at: DateTime.utc_now()]
            ],
            conflict_target: :key,
            returning: true
          )

        record_browser_session_policy(key)
        retire_disabled_mcp_oauth(key)
        purge_detection(key)

        Repo.insert!(%SettingChange{
          correlation_id: Ixway.Commands.correlation_id(),
          plan_id: Ixway.Commands.plan_id(),
          setting_key: key,
          old_value: old && old.value,
          new_value: wrapped,
          changed_by_id: actor_id,
          source: Ixway.Changes.source(source)
        })

        setting
      end)
    end
  end

  @doc "Current edit revision, including reset tombstones."
  @spec revision(key :: String.t()) :: non_neg_integer()
  def revision(key) do
    case Repo.get(Ixway.Operator.SettingRevision, key) do
      nil -> 0
      row -> row.revision
    end
  end

  @doc "Current stored revisions for selected keys, including reset tombstones; absent keys are omitted."
  @spec revisions(keys :: [String.t()]) :: %{String.t() => non_neg_integer()}
  def revisions(keys) when is_list(keys) do
    Repo.all(
      from r in Ixway.Operator.SettingRevision,
        where: r.key in ^keys,
        select: {r.key, r.revision}
    )
    |> Map.new()
  end

  defp revisions do
    Repo.all(Ixway.Operator.SettingRevision) |> Map.new(&{&1.key, &1.revision})
  end

  defp lock_edit("security.require_mfa_for_authority_roles"),
    do: lock_edit("security.require_mfa_for_all_roles")

  defp lock_edit(key) do
    Repo.query!("SELECT pg_advisory_xact_lock(29092026, hashtext($1))", [key])
  end

  # Issuance, activity writes and revocation already use the authority lock.
  # Acquire it before the setting edit lock, like the checked setting path.
  defp lock_security_policy(key) when key in [@browser_session_idle_key, @control_mcp_oauth_key],
    do: Ixway.Access.lock!()

  defp lock_security_policy(_key), do: :ok

  defp record_browser_session_policy(@browser_session_idle_key = key) do
    Repo.query!(
      """
      INSERT INTO browser_session_idle_fences(minutes, revision) VALUES ($1, $2)
      ON CONFLICT (minutes) DO UPDATE SET revision = EXCLUDED.revision
      """,
      [current_resolution(key).value, revision(key)]
    )
  end

  defp record_browser_session_policy(_key), do: :ok

  @doc "Resolve the control MCP authorization switch from the primary, without cache lag."
  @spec control_mcp_oauth_enabled?() :: boolean()
  def control_mcp_oauth_enabled?, do: current_resolution(@control_mcp_oauth_key).value == true

  @doc "Fence consent and codes across saved changes to the Control MCP OAuth policy."
  @spec control_mcp_oauth_revision() :: non_neg_integer()
  def control_mcp_oauth_revision, do: revision(@control_mcp_oauth_key)

  @doc "Retire credentials when a deployment boots with Control MCP OAuth disabled."
  @spec fence_disabled_mcp_oauth_at_boot() :: :ok
  def fence_disabled_mcp_oauth_at_boot do
    if Ixway.Commands.writable?() and not control_mcp_oauth_enabled?() do
      {:ok, :ok} = Repo.transaction(&fence_disabled_mcp_oauth/0)
    end

    :ok
  end

  defp fence_disabled_mcp_oauth do
    lock_security_policy(@control_mcp_oauth_key)
    lock_edit(@control_mcp_oauth_key)

    if not control_mcp_oauth_enabled?() do
      bump_revision(@control_mcp_oauth_key)
      Tokens.revoke_oauth_grants()
    end

    :ok
  end

  # Turning detection off deletes its stored results in the same commit's wake.
  defp purge_detection("efficiency.detection" = key) do
    if current_resolution(key).value == "off", do: Purge.request()
    :ok
  end

  defp purge_detection(_key), do: :ok

  defp retire_disabled_mcp_oauth(@control_mcp_oauth_key) do
    if not control_mcp_oauth_enabled?(), do: Tokens.revoke_oauth_grants()
    :ok
  end

  defp retire_disabled_mcp_oauth(_key), do: :ok

  defp ensure_mfa_editable!("security.require_mfa_for_authority_roles") do
    key = "security.require_mfa_for_all_roles"

    if current_values([key])[key],
      do: Repo.rollback("Disable the all-roles authenticator requirement first.")
  end

  defp ensure_mfa_editable!(_key), do: :ok

  defp bump_revision(key) do
    Repo.query!(
      "INSERT INTO operator_setting_revisions(key, revision) VALUES ($1, 1) ON CONFLICT (key) DO UPDATE SET revision = operator_setting_revisions.revision + 1",
      [key]
    )
  end

  @typedoc "The accepted value and edit revision inside the writer’s transaction."
  @type edited :: %{
          :key => String.t(),
          :value => term(),
          :source => :store | :default,
          :revision => non_neg_integer(),
          optional(:catalogue) => GatewayConfig.catalogue_status()
        }

  @doc "Checked compare-and-swap write. Conflict leaves the submitted input intact."
  @spec put_checked(
          scope :: Ixway.Accounts.Scope.t(),
          key :: String.t(),
          value :: term(),
          expected_revision :: non_neg_integer() | nil,
          source :: String.t()
        ) :: {:ok, edited()} | {:error, term()}
  def put_checked(scope, key, value, expected_revision, source \\ "browser") do
    with {:ok, setting} <-
           checked_edit(scope, key, expected_revision, fn ->
             persist_as(scope, key, value, source)
           end) do
      publish(setting)
      edited_result(key, setting)
    end
  end

  defp persist_as(scope, key, value, source) do
    with :ok <- credential_binding_authority(scope, key, value),
         do: persist(key, value, scope.user && scope.user.id, source)
  end

  # A price feed is a URL plus, optionally, the environment variable whose
  # value is sent to it as a bearer token. `configure_pricing` (finance) is
  # enough to manage prices and credential-less feeds, but binding a credential
  # to a destination is what `configure_gateway` governs for providers, so a
  # write that adds or changes such a pairing needs that capability as well.
  # Keeping or removing an existing pairing, or editing the rest of its row,
  # stays a pricing change. The comparison is against the persisted row, read
  # under the edit lock `checked_edit/4` holds, never the cached value.
  defp credential_binding_authority(scope, "routing.tariff_sources", value) do
    if feed_bindings(value) -- feed_bindings(persisted_value("routing.tariff_sources")) == [],
      do: :ok,
      else: require_gateway_authority(scope)
  end

  # Labeling sends a stored provider secret to `extract.base_url` /
  # `extract.gateway_url`. `configure_intelligence` manages extraction, but
  # pairing a credential with a destination is what `configure_gateway`
  # governs, so a write that changes a destination while a credential is bound
  # to it, or binds a different credential, needs that capability as well.
  # Clearing a credential, or editing a destination nothing is bound to, stays
  # an intelligence change.
  defp credential_binding_authority(scope, key, value) do
    case CredentialDestination.binding(key) do
      nil ->
        :ok

      {:destination, credential_keys} ->
        if value != persisted_value(key) and
             Enum.any?(credential_keys, &bound?(persisted_value(&1))),
           do: require_gateway_authority(scope),
           else: :ok

      :credential ->
        if bound?(value) and value != persisted_value(key),
          do: require_gateway_authority(scope),
          else: :ok
    end
  end

  defp bound?(name), do: is_binary(name) and name != ""

  defp require_gateway_authority(scope),
    do: Ixway.Access.authorize(scope, effective_authority(scope, :configure_gateway), nil)

  # The stored value, read from Postgres: called under the edit lock, so a
  # concurrent writer cannot make it stale. With no row the effective value is
  # the deployment's or the default.
  defp persisted_value(key) do
    case Repo.get(Setting, key) do
      %Setting{value: %{"value" => stored}} ->
        restore(stored, Map.fetch!(Catalogue.definitions(), key).type)

      nil ->
        value!(key)
    end
  end

  defp feed_bindings(sources) when is_map(sources) do
    for {_id, %{"token_env" => env} = row} <- sources, env not in [nil, ""], do: {row["url"], env}
  end

  defp feed_bindings(_other), do: []

  @doc """
  A topology import (ADR-0252, Consequences): on a managed installation only
  the customer-owned fields apply and the rest come back as refusals; the
  write is then the ordinary checked one, so it is held to the same field
  check. A standalone installation applies the whole document and refuses
  nothing.
  """
  @spec import_topology(
          scope :: term(),
          document :: map(),
          expected_revision :: integer(),
          source :: String.t()
        ) :: {:ok, map(), [String.t()]} | {:error, term()}
  def import_topology(scope, document, expected_revision, source \\ "import")
      when is_map(document) do
    {admitted, refused} =
      if Ixway.ManagedPolicy.managed?(),
        do:
          Ixway.ManagedPolicy.Gateway.admit(
            document,
            Ixway.ManagedPolicy.Gateway.baseline("gateway.topology")
          ),
        else: {document, []}

    with {:ok, resolved} <-
           put_checked(scope, "gateway.topology", admitted, expected_revision, source),
         do: {:ok, resolved, refused}
  end

  @doc "Checked reset retains its edit revision even when no stored value remains."
  @spec reset_checked(
          scope :: Ixway.Accounts.Scope.t(),
          key :: String.t(),
          expected_revision :: non_neg_integer() | nil,
          source :: String.t()
        ) :: {:ok, edited()} | {:error, term()}
  def reset_checked(scope, key, expected_revision, source \\ "browser") do
    with {:ok, _} <-
           checked_edit(scope, key, expected_revision, fn ->
             checked_delete(scope, key, source)
           end) do
      publish_reset(key)
      edited_result(key, nil)
    end
  end

  # A checked command may still be inside its outer transaction. Describe the
  # accepted edit without publishing it to the gateway's shared cache early.
  defp edited_result(key, setting) do
    definition = Map.fetch!(Catalogue.definitions(), key)
    {value, source} = edited_value(setting, definition)
    resolved = %{key: key, value: value, source: source, revision: revision(key)}
    {:ok, edited_catalogue(resolved)}
  end

  defp edited_value(nil, definition), do: {default_value(definition.default), :default}

  defp edited_value(setting, definition),
    do: {restore(setting.value["value"], definition.type), :store}

  defp edited_catalogue(%{key: "gateway.topology", value: value} = resolved) do
    catalogue =
      case value do
        empty when empty == %{} ->
          GatewayConfig.catalogue_status(Application.get_env(:ixway, Ixway.Gateway, []))

        _ ->
          {:ok, preview} = GatewayConfig.preview(value)
          preview.catalogue
      end

    Map.put(resolved, :catalogue, catalogue)
  end

  defp edited_catalogue(resolved), do: resolved

  defp checked_delete(scope, key, source) do
    with :ok <- Authority.setting_write(key),
         {:ok, definition} <- fetch_definition(key),
         :ok <- Ixway.ManagedPolicy.setting_write(key),
         :ok <- ensure_unlocked(definition),
         do: delete_stored_setting(key, scope.user && scope.user.id, source)
  end

  # ADR-0214: each key is written under its Configure area's capability, so a
  # finance account can change a price and not a retention period. Group names
  # are the key's prefix; a key with no known group falls back to the union
  # (`operator_manage`), which only an owner or operator holds.
  @privacy_keys ~w(gateway.raw_capture gateway.new_key_capture query.prose_visible ask.include_content extract.session_tier extract.ephemeral intel.contribute)
  # Shown and edited under Pricing › Feeds, whatever its prefix says.
  @pricing_keys ~w(routing.tariff_sources)
  @authority_groups %{
    # The bill's declarations sit on Data & Privacy (ADR-0297).
    "aibom" => :configure_privacy,
    "analytics" => :configure_privacy,
    "audit" => :configure_privacy,
    "retention" => :configure_privacy,
    "outputs" => :configure_privacy,
    "efficiency" => :configure_privacy,
    "insights" => :configure_privacy,
    "pricing" => :configure_pricing,
    "gateway" => :configure_gateway,
    "routing" => :configure_gateway,
    "shaping" => :configure_gateway,
    "prompt_cache" => :configure_gateway,
    "semantic_cache" => :configure_gateway,
    "extract" => :configure_intelligence,
    "ask" => :configure_intelligence,
    "intel" => :configure_intelligence,
    "intelligence" => :configure_gateway,
    "classify" => :configure_intelligence,
    "sessions" => :configure_intelligence,
    "inference_debt" => :configure_intelligence,
    "query" => :configure_intelligence,
    # Sign-in policy, on Access › Security: a security admin's (ADR-0260).
    "security" => :configure_signin,
    "metrics" => :operate_instance,
    "execution" => :operate_instance,
    "mailer" => :operate_instance,
    "observe" => :operate_instance,
    "jobs" => :operate_instance,
    "egress" => :operate_instance,
    "tail" => :operate_instance
  }

  @doc "The capability a write of this setting needs: its area's Configure action, else `:operator_manage`."
  @spec authority(key :: String.t()) :: atom()
  def authority(key) when key in @privacy_keys, do: :configure_privacy
  def authority(key) when key in @pricing_keys, do: :configure_pricing

  def authority(key) when is_binary(key) do
    [group | _] = String.split(key, ".", parts: 2)
    Map.get(@authority_groups, group, :operator_manage)
  end

  def authority(_key), do: :operator_manage

  @doc """
  The action to check for a scope that must hold `action`. An automation
  identity can only be given `operator_manage` (the union of the operator's
  Configure areas), so it stands in for them, except for privacy, which no
  automation identity may hold.
  """
  @spec effective_authority(scope :: struct() | nil, action :: atom()) :: atom()
  def effective_authority(%{actor_type: :service}, :configure_privacy), do: :configure_privacy

  def effective_authority(%{actor_type: :service}, action) do
    if action in Ixway.Access.configure_actions(), do: :operator_manage, else: action
  end

  def effective_authority(_scope, action), do: action

  defp checked_edit(%{actor_type: :human} = scope, @control_mcp_oauth_key = key, expected, fun),
    do: edit_with_authority(scope, key, expected, fun)

  defp checked_edit(_scope, @control_mcp_oauth_key, _expected, _fun), do: {:error, :forbidden}

  defp checked_edit(scope, key, expected, fun), do: edit_with_authority(scope, key, expected, fun)

  defp edit_with_authority(scope, key, expected, fun) do
    action = effective_authority(scope, authority(key))

    Ixway.Access.with_authority(scope, action, nil, fn ->
      lock_topology(key)
      lock_edit(key)

      if is_integer(expected) and revision(key) == expected,
        do: fun.(),
        else: {:error, :stale_revision}
    end)
  end

  defp lock_topology(key)
       when key in ~w(gateway.topology intelligence.connections ask.model extract.model),
       do: Repo.query!("SELECT pg_advisory_xact_lock(81473, 1)")

  defp lock_topology(_), do: :ok

  # Every delayed publisher reloads current committed state under the writers'
  # locks. A captured older update or reset can never reinstall stale policy.
  @doc false
  @spec publish(Setting.t()) :: :ok
  def publish(%Setting{key: key}),
    do: Ixway.Commands.after_commit(fn -> publish_current(key, :updated) end)

  defp publish_reset(key),
    do: Ixway.Commands.after_commit(fn -> publish_current(key, :reset) end)

  defp publish_current(key, event) do
    refresh_current(key, true)
    Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, {__MODULE__, node(), {event, key}})
    :ok
  end

  @doc false
  @spec refresh_current(key :: String.t(), force? :: boolean()) :: :ok
  def refresh_current(key, force? \\ false) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        lock_topology(key)
        lock_edit(key)
        previous = SettingsCache.stored(key)
        SettingsCache.refresh(key)

        if force? or previous != SettingsCache.stored(key) do
          apply_change(key)
          SettingsCache.broadcast(key)
        end

        :ok
      end)

    :ok
  end

  @doc "Removes the stored layer so the environment or compiled configuration wins again."
  @spec reset(String.t(), binary() | nil, String.t()) ::
          {:ok, resolved()} | {:error, write_error()}
  def reset(key, actor_id \\ nil, source \\ "internal") do
    with :ok <- Authority.setting_write(key),
         {:ok, definition} <- fetch_definition(key),
         :ok <- Ixway.ManagedPolicy.setting_write(key),
         :ok <- ensure_unlocked(definition),
         {:ok, _} <- delete_stored_setting(key, actor_id, source) do
      publish_reset(key)

      key
      |> resolve()
      |> attach_catalogue_status_result(key)
    end
  end

  defp delete_stored_setting(key, actor_id, source) do
    Repo.transaction(fn ->
      lock_security_policy(key)
      lock_topology(key)
      lock_edit(key)
      ensure_mfa_editable!(key)
      bump_revision(key)

      case Repo.get(Setting, key) do
        nil ->
          :ok

        setting ->
          ensure_connections_removable!(key, setting, %{})
          Repo.delete!(setting)
          record_browser_session_policy(key)
          retire_disabled_mcp_oauth(key)
          purge_detection(key)

          Repo.insert!(%SettingChange{
            correlation_id: Ixway.Commands.correlation_id(),
            plan_id: Ixway.Commands.plan_id(),
            setting_key: key,
            old_value: setting.value,
            new_value: nil,
            changed_by_id: actor_id,
            source: Ixway.Changes.source(source)
          })
      end
    end)
  end

  defp ensure_connections_removable!("intelligence.connections", %{value: %{"value" => old}}, new) do
    removed = Map.keys(old) -- Map.keys(new)

    if removed != [] and Map.take(Assignments.references(), removed) != %{},
      do: Repo.rollback("Unassign the connection from its features before removing it.")
  end

  defp ensure_connections_removable!(_key, _old, _new), do: :ok

  # The admin controller puts whatever `put/4` returns straight into a JSON
  # body, so a structured reason there is a 500 on
  # `PUT /api/admin/settings/:key`. A validator that already wrote a sentence
  # (the topology's "backend x: base_url must be an http(s) URL") keeps it:
  # a string encodes, and "invalid value" for a whole topology document left
  # the operator guessing which of its fields to fix. Anything structured
  # still collapses to the atom its caller is spec'd for; the environment
  # layer renders those as sentences through `message/1`.
  defp checked(value, type) do
    with {:ok, validated} <- validate(value, type),
         :ok <- proven(validated, type) do
      {:ok, validated}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      {:error, _structured} -> {:error, :invalid_value}
    end
  end

  # The store layer's second gate on the allowlist: a
  # lossy family needs committed benchmark harness evidence that cost per solved task
  # held or improved (`Ixway.Shape.Quality.cleared?/1`). Store-only on
  # purpose — the environment layer is the operator's explicit override and
  # is how a benchmark run arms an unproven family to gather that
  # evidence. Off the request path: a store write is an admin action.
  defp proven(names, :family_list) do
    case Enum.filter(names, &(Ixway.Shape.lossy?(&1) and not Quality.cleared?(&1))) do
      [] -> :ok
      unproven -> {:error, {:unproven_lossy, unproven}}
    end
  end

  defp proven(_value, _type), do: :ok

  defp fetch_definition(key) do
    case Map.fetch(Catalogue.definitions(), key) do
      {:ok, definition} -> {:ok, definition}
      :error -> {:error, :unknown_setting}
    end
  end

  defp resolve_definition(key, definition, lookup \\ &stored_value/1)

  defp resolve_definition(key, %{env: nil} = definition, lookup),
    do: resolve_stored(key, default_value(definition.default), lookup)

  defp resolve_definition(key, definition, lookup) do
    case System.get_env(definition.env) do
      value when is_binary(value) and value != "" ->
        parsed(key, definition, value, read(value, definition.type), lookup)

      _unset ->
        resolve_stored(key, default_value(definition.default), lookup)
    end
  end

  defp parsed(key, _definition, _raw, {:ok, value}, _lookup),
    do: {:ok, %{key: key, value: value, source: :environment}}

  # An environment value this setting cannot read. It does not win, and it
  # does not raise: the layers below it resolve exactly as if the variable
  # were unset — `source` still names the layer that supplied the value, so a
  # caller keying on `:default` is unaffected — and `invalid` carries the
  # variable, its raw value and a sentence, for `/settings` and
  # `GET /api/admin/settings` to show.
  defp parsed(key, definition, raw, {:error, reason}, lookup) do
    {:ok, fallback} = resolve_stored(key, default_value(definition.default), lookup)
    invalid = %{env: definition.env, raw: raw, reason: message(reason)}

    :telemetry.execute([:ixway, :settings, :invalid_environment], %{count: 1}, %{
      key: key,
      env: definition.env
    })

    warn_once(key, invalid)

    {:ok, Map.put(fallback, :invalid, invalid)}
  end

  # Once per key and value, not once per resolution: `shaping.enabled` is
  # read on the request path, and a warning there is a flood rather than a
  # signal. The guard is a `:persistent_term` read, which is a pointer load;
  # the write happens at most once per distinct misconfiguration.
  defp warn_once(key, %{env: env, raw: raw, reason: reason} = invalid) do
    if :persistent_term.get({__MODULE__, :warned, key}, nil) != invalid do
      :persistent_term.put({__MODULE__, :warned, key}, invalid)

      Logger.warning(
        "#{env}=#{inspect(raw)} cannot be read as #{key}: #{reason}. " <>
          "Falling back to the stored or default value; unset or correct the variable."
      )
    end

    :ok
  end

  defp message(:expected_boolean), do: "expected a boolean: true/false, 1/0, yes/no, or on/off"
  defp message(:expected_positive_integer), do: "expected a positive integer"

  defp message(:expected_non_negative_integer),
    do: "expected a whole number of zero or more"

  defp message(:expected_number), do: "expected a number"
  defp message({:expected_one_of, allowed}), do: "expected one of #{Enum.join(allowed, ", ")}"

  defp message({:unknown_families, names}),
    do: "no such shaping family: #{Enum.join(names, ", ")}"

  defp message({:lossy_without_retrieval, names}),
    do:
      "a lossy family needs the retrieval channel (shaping.retrieval is off): " <>
        Enum.join(names, ", ")

  # Last clause is a variable rather than `:invalid_value` plus a catch-all:
  # it is the same sentence either way, and a total function here means a
  # reason nobody anticipated still reaches the operator as prose instead of
  # raising `FunctionClauseError` on the request path.
  defp message(sentence) when is_binary(sentence), do: sentence
  defp message(_invalid_value_or_unanticipated), do: "not a value this setting accepts"

  defp resolve_stored(key, default, lookup) do
    # A stale/previously stored value cannot override deployment ownership.
    # Apply this to authoritative SQL reads and the request-path cache alike.
    # A customer document whose fields the host partly owns (ADR-0252) takes
    # the host's document as its default, and a stored one that fails the
    # field check's static half is ignored the same way.
    locked = Ixway.ManagedPolicy.setting_locked?(key)
    host_default = locked or managed_document?(key)
    stored = if locked, do: [], else: admissible(lookup.(key), key)

    default =
      if host_default, do: Ixway.ManagedPolicy.setting_default(key, default), else: default

    case stored do
      [{^key, %{"value" => value}}] ->
        definition = Map.fetch!(Catalogue.definitions(), key)
        {:ok, %{key: key, value: restore(value, definition.type), source: :store}}

      [] ->
        {:ok, %{key: key, value: default, source: :default}}
    end
  end

  defp managed_document?(key),
    do: Ixway.ManagedPolicy.field_checked?(key) and Ixway.ManagedPolicy.managed?()

  defp admissible([{key, %{"value" => value}}] = stored, key) do
    if Ixway.ManagedPolicy.stored_admissible?(key, value), do: stored, else: []
  end

  defp admissible(stored, _key), do: stored

  # JSONB round-trips atoms as strings. Infinity is the only atom in the
  # public setting value contract; restore it before a hot-path consumer sees
  # the stored layer.
  defp restore("infinity", :positive_integer_or_infinity), do: :infinity
  defp restore(value, _type), do: value

  defp stored_value(key), do: SettingsCache.stored(key)

  defp ensure_unlocked(%{env: nil}), do: :ok

  defp ensure_unlocked(%{env: env}) do
    if System.get_env(env) in [nil, ""], do: :ok, else: {:error, :environment_locked}
  end

  defp validate(nil, type) when type in [:nullable_string, :nullable_url, :nullable_boolean],
    do: {:ok, nil}

  defp validate(nil, :nullable_pinned_revision), do: {:ok, nil}

  defp validate(nil, :nullable_positive_integer), do: {:ok, nil}
  defp validate(nil, :audit_retention_days), do: {:ok, nil}

  # A floor: a security administrator cannot shorten the evidence of their
  # own actions to a day. Smaller values already stored are clamped where
  # pruning reads them (`Ixway.Access.AuditLog.prune/0`).
  defp validate(value, :audit_retention_days)
       when is_integer(value) and value >= @audit_retention_floor_days,
       do: {:ok, value}

  defp validate(value, :nullable_string) when is_binary(value) and value != "", do: {:ok, value}

  defp validate(value, :analytics_endpoint) do
    if UsagePolicy.endpoint?(value),
      do: {:ok, value},
      else: {:error, :invalid_value}
  end

  defp validate(value, :analytics_domain) when is_binary(value) do
    if Regex.match?(~r/\A[a-zA-Z0-9_.-]{1,100}\z/, value),
      do: {:ok, value},
      else: {:error, :invalid_value}
  end

  defp validate(value, :analytics_minimum_events)
       when is_integer(value) and value >= 10 and value <= 1_000_000, do: {:ok, value}

  defp validate(value, :analytics_retention_days)
       when is_integer(value) and value >= 1 and value <= 365, do: {:ok, value}

  defp validate(value, :nullable_url) when is_binary(value) do
    if String.starts_with?(value, ["http://", "https://"]),
      do: {:ok, value},
      else: {:error, :invalid_value}
  end

  defp validate(value, :boolean) when is_boolean(value), do: {:ok, value}
  defp validate(value, :nullable_boolean) when is_boolean(value), do: {:ok, value}

  defp validate(value, :positive_integer) when is_integer(value) and value > 0, do: {:ok, value}

  defp validate(value, :browser_session_idle_minutes) when value in @browser_session_idle_presets,
    do: {:ok, value}

  defp validate(value, :task_intent_blocking_ms) when is_integer(value) and value in 1..5_000,
    do: {:ok, value}

  defp validate(_value, :task_intent_blocking_ms),
    do: {:error, "expected a whole number of milliseconds between 1 and 5000"}

  defp validate(value, :non_negative_integer) when is_integer(value) and value >= 0,
    do: {:ok, value}

  defp validate(value, :fingerprint_bits)
       when is_integer(value) and value > 0 and rem(value, 8) == 0,
       do: {:ok, value}

  defp validate(value, :nullable_positive_integer) when is_integer(value) and value > 0,
    do: {:ok, value}

  defp validate(:infinity, :positive_integer_or_infinity), do: {:ok, :infinity}

  defp validate(value, :positive_integer_or_infinity) when is_integer(value) and value > 0,
    do: {:ok, value}

  defp validate(value, :gateway_topology) when is_map(value), do: GatewayConfig.validate(value)

  defp validate(value, :json_object) when is_map(value), do: {:ok, json_safe(value)}
  defp validate(value, :route_tariffs), do: Tariffs.validate(value)
  defp validate(value, :aibom_document), do: AIBOMDeclarations.validate({:document, value})
  defp validate(value, :aibom_suppliers), do: AIBOMDeclarations.validate({:suppliers, value})

  defp validate(value, :routing_profiles), do: RoutingConfig.validate(value, :profiles)

  defp validate(value, :extraction_decisions),
    do: DecisionConfig.validate(value)

  defp validate(value, :intelligence_connections),
    do: Connections.validate(value)

  defp validate(value, :system_one_profiles),
    do: Ixway.Routing.Intelligence.Config.validate(value)

  defp validate(value, :routing_dispatch), do: RoutingConfig.validate(value, :dispatch)

  defp validate(value, :routing_native_batches),
    do: RoutingConfig.validate(value, :native_batches)

  defp validate(value, :routing_tariffs), do: RoutingConfig.validate(value, :tariffs)
  defp validate(value, :json_list) when is_list(value), do: {:ok, json_safe(value)}

  defp validate(value, :string_list) when is_list(value) do
    if Enum.all?(value, &(is_binary(&1) and &1 != "")),
      do: {:ok, Enum.uniq(value)},
      else: {:error, :invalid_value}
  end

  # A list of shaping family names, each one this build ships; an unknown
  # name is refused at the point of change rather than ignored at read time.
  defp validate(value, :family_list) when is_list(value) do
    names = Enum.map(value, &to_string/1)

    with [] <- Enum.reject(names, &(&1 in Ixway.Shape.family_names())),
         [] <- lossy_without_retrieval(names) do
      {:ok, Enum.uniq(names)}
    else
      {:lossy, lossy} -> {:error, {:lossy_without_retrieval, lossy}}
      unknown -> {:error, {:unknown_families, unknown}}
    end
  end

  defp validate(value, {:enum, allowed}) do
    if value in allowed, do: {:ok, value}, else: {:error, :invalid_value}
  end

  defp validate(value, :float) when is_number(value) and value >= 0 and value <= 1,
    do: {:ok, value * 1.0}

  defp validate(value, :positive_float) when is_number(value) and value > 0,
    do: {:ok, value * 1.0}

  defp validate(value, :nullable_pinned_revision) when is_binary(value) do
    if Regex.match?(~r/^[0-9a-f]{7,64}$/i, value),
      do: {:ok, value},
      else: {:error, :invalid_value}
  end

  defp validate(_value, _type), do: {:error, :invalid_value}

  # The rule that a lossy family needs the retrieval channel,
  # on whichever layer names it. Checked at the write for the store and at
  # every read for the environment, so the two cannot drift. `resolve/1` on
  # a *different* key from inside a resolution is fine — the channel's
  # switch is a boolean with no validation of its own.
  defp lossy_without_retrieval(names) do
    case Enum.filter(names, &Ixway.Shape.lossy?/1) do
      [] -> []
      lossy -> if retrieval_on?(), do: [], else: {:lossy, lossy}
    end
  end

  defp retrieval_on? do
    match?({:ok, %{value: true}}, resolve("shaping.retrieval"))
  end

  # The environment layer, end to end: parse the string, then hold it to the
  # *same* `validate/2` the store layer passes through. Two parsers for one
  # setting is how the layers drift — the float threshold was bounded to 0..1
  # when written through the store and unbounded when written through the
  # environment, and the family allowlist was validated in one and silently
  # discarded in the other.
  # A deployment-owned audit retention below the floor is raised to it rather
  # than refused: refusing would fall back to keeping history indefinitely, a
  # silent change from what the deployment configured before the floor existed.
  defp read(value, :audit_retention_days = type) do
    with {:ok, parsed} <- parse(value, type) do
      validate(
        if(is_integer(parsed), do: max(parsed, @audit_retention_floor_days), else: parsed),
        type
      )
    end
  end

  defp read(value, type) do
    with {:ok, parsed} <- parse(value, type), do: validate(parsed, type)
  end

  # Every clause is total: an environment value that will not parse comes back
  # as `{:error, reason}` and is handled by `parsed/4`. Nothing here raises,
  # because `resolve/1` is reachable from the gateway plug.
  defp parse(value, type)
       when value in ["", "null", "none"] and type in [:nullable_string, :nullable_url],
       do: {:ok, nil}

  defp parse(value, :nullable_pinned_revision) when value in ["", "null", "none"],
    do: {:ok, nil}

  defp parse(value, :nullable_string), do: {:ok, value}
  defp parse(value, :nullable_url), do: {:ok, value}
  defp parse(value, :analytics_endpoint) when value in ["", "null", "none"], do: {:ok, nil}
  defp parse(value, :analytics_endpoint), do: parse(value, :nullable_url)
  defp parse(value, :analytics_domain), do: {:ok, value}

  defp parse(value, type) when type in [:analytics_minimum_events, :analytics_retention_days],
    do: parse(value, :positive_integer)

  defp parse(value, :nullable_pinned_revision), do: {:ok, value}
  # `true` was the only truthy spelling, so `IXWAY_SHAPING=1` — the obvious
  # thing to type — fell through to the `false` default and the switch stayed
  # off with only a `warn_once` line. Same trap the `:float` clause below
  # already fixed for `"1"`. Accept the forms a person actually writes for a
  # boolean, case- and space-insensitive; `2`, `maybe`, `""` still fail loudly
  # through the last clause.
  defp parse(value, :boolean) do
    case value |> String.trim() |> String.downcase() do
      truthy when truthy in ~w(true 1 yes on) -> {:ok, true}
      falsy when falsy in ~w(false 0 no off) -> {:ok, false}
      _neither -> {:error, :expected_boolean}
    end
  end

  defp parse(value, :nullable_boolean) when value in ["", "null", "default"], do: {:ok, nil}
  defp parse(value, :nullable_boolean), do: parse(value, :boolean)

  defp parse(value, :positive_integer) do
    case Integer.parse(value) do
      {parsed, ""} when parsed > 0 -> {:ok, parsed}
      _not_a_positive_integer -> {:error, :expected_positive_integer}
    end
  end

  defp parse(value, :task_intent_blocking_ms), do: parse(value, :positive_integer)
  defp parse(value, :browser_session_idle_minutes), do: parse(value, :positive_integer)
  defp parse(value, :fingerprint_bits), do: parse(value, :positive_integer)

  # Zero is a meaningful setting here, not an empty one: it is how a floor is
  # turned off, which is different from a floor of one byte.
  defp parse(value, :non_negative_integer) do
    case Integer.parse(value) do
      {parsed, ""} when parsed >= 0 -> {:ok, parsed}
      _not_a_non_negative_integer -> {:error, :expected_non_negative_integer}
    end
  end

  defp parse(value, type)
       when type in [:nullable_positive_integer, :audit_retention_days] and
              value in ["", "null", "none"],
       do: {:ok, nil}

  defp parse(value, :audit_retention_days), do: parse(value, :positive_integer)

  defp parse(value, :nullable_positive_integer), do: parse(value, :positive_integer)

  defp parse(value, :positive_integer_or_infinity) do
    if String.downcase(String.trim(value)) == "infinity",
      do: {:ok, :infinity},
      else: parse(value, :positive_integer)
  end

  defp parse(value, :string_list), do: {:ok, String.split(value, ",", trim: true)}

  # Split only; `validate/2` is what refuses an unknown name, on both layers.
  defp parse(value, :family_list),
    do: {:ok, value |> String.split([",", " "], trim: true) |> Enum.uniq()}

  defp parse(value, type) when type in [:json_object, :json_list] do
    case Jason.decode(value) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _reason} -> {:error, :invalid_value}
    end
  end

  defp parse(value, {:enum, allowed}) do
    if value in allowed, do: {:ok, value}, else: {:error, {:expected_one_of, allowed}}
  end

  # `String.to_float/1` refused "1", which is a legal value for every float
  # setting here and the same class of trap as the boolean. The 0..1 bound is
  # `validate/2`'s, so both layers apply it.
  defp parse(value, :float) do
    case Float.parse(value) do
      {parsed, ""} -> {:ok, parsed}
      _not_a_number -> {:error, :expected_number}
    end
  end

  defp parse(value, :positive_float), do: parse(value, :float_unbounded)

  defp parse(value, :float_unbounded) do
    case Float.parse(value) do
      {parsed, ""} -> {:ok, parsed}
      _not_a_number -> {:error, :expected_number}
    end
  end

  defp cast_input(value, type)
       when type in [
              :gateway_topology,
              :routing_profiles,
              :system_one_profiles,
              :intelligence_connections,
              :extraction_decisions,
              :route_tariffs,
              :aibom_document,
              :aibom_suppliers,
              :routing_dispatch,
              :routing_tariffs,
              :routing_native_batches
            ] and
              is_map(value),
       do: {:ok, value}

  defp cast_input(value, type)
       when type in [
              :gateway_topology,
              :routing_profiles,
              :system_one_profiles,
              :intelligence_connections,
              :extraction_decisions,
              :route_tariffs,
              :aibom_document,
              :aibom_suppliers,
              :routing_dispatch,
              :routing_tariffs,
              :routing_native_batches
            ] and
              is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _invalid -> {:error, :invalid_value}
    end
  end

  defp cast_input(value, type) when is_binary(value), do: parse(value, type)
  defp cast_input(value, _type), do: {:ok, value}

  defp default_value({:config, namespace, key, fallback}) do
    config = Application.get_env(:ixway, namespace, []) || []
    config |> Keyword.get(key, fallback) |> expand_default()
  end

  defp default_value({:config_json, namespace, key, fallback}) do
    namespace
    |> then(&Application.get_env(:ixway, &1, []))
    |> Kernel.||([])
    |> Keyword.get(key, fallback)
    |> json_safe()
  end

  defp default_value({:nested_config, namespace, path, fallback}) do
    config = Application.get_env(:ixway, namespace, []) || []
    get_in(config, path) || fallback
  end

  defp default_value(:batch_provider_available),
    do: Ixway.Gateway.Registry.batch_provider_available?()

  defp default_value({:mailer_adapter}), do: MailerConfig.current_adapter()
  defp default_value({:mailer_from}), do: MailerConfig.current_from()

  # A dev-env task that must not be a second Oban node sets `queues: false`
  # (`mix ixway.cache_truth`, `mix ixway.outputs.backfill`); the default is
  # then the fallback, not a crash.
  defp default_value({:config_queue, queue, fallback}) do
    case :ixway |> Application.get_env(Oban, []) |> Keyword.get(:queues, []) do
      queues when is_list(queues) ->
        case Keyword.get(queues, queue, fallback) do
          options when is_list(options) -> Keyword.get(options, :limit, fallback)
          limit -> limit
        end

      _off ->
        fallback
    end
  end

  defp default_value(value), do: value

  defp expand_default({:schedulers_fraction, divisor}),
    do: max(div(System.schedulers_online(), divisor), 1)

  defp expand_default(value), do: value

  defp json_safe(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp json_safe(%Decimal{} = value), do: Decimal.to_string(value, :normal)

  defp json_safe(value) when is_map(value) do
    Map.new(value, fn {key, nested} -> {to_string(key), json_safe(nested)} end)
  end

  defp json_safe(value) when is_list(value) do
    if Keyword.keyword?(value),
      do: value |> Map.new() |> json_safe(),
      else: Enum.map(value, &json_safe/1)
  end

  defp json_safe(value) when is_atom(value), do: Atom.to_string(value)
  defp json_safe(value), do: value

  defp public_type({:enum, _allowed}), do: :enum
  defp public_type(:analytics_endpoint), do: :nullable_url
  defp public_type(:audit_retention_days), do: :nullable_positive_integer
  defp public_type(:analytics_domain), do: :string

  defp public_type(type) when type in [:analytics_minimum_events, :analytics_retention_days],
    do: :positive_integer

  defp public_type(:task_intent_blocking_ms), do: :positive_integer
  defp public_type(:browser_session_idle_minutes), do: :enum
  defp public_type(:fingerprint_bits), do: :positive_integer

  defp public_type(type)
       when type in [
              :routing_profiles,
              :system_one_profiles,
              :intelligence_connections,
              :extraction_decisions,
              :route_tariffs,
              :aibom_document,
              :aibom_suppliers,
              :routing_dispatch,
              :routing_tariffs,
              :routing_native_batches
            ],
       do: :json_object

  defp public_type(type), do: type

  defp options({:enum, allowed}), do: allowed

  defp options(:browser_session_idle_minutes),
    do: Enum.map(@browser_session_idle_presets, &Integer.to_string/1)

  defp options(:boolean), do: ["true", "false"]
  defp options(:nullable_boolean), do: ["default", "true", "false"]
  defp options(:positive_integer_or_infinity), do: ["infinity"]
  defp options(_type), do: []

  defp apply_change("intelligence.connections") do
    if Process.whereis(Ixway.Gateway.Registry), do: Ixway.Gateway.Registry.refresh_catalogue()
    :ok
  end

  defp apply_change("gateway.topology") do
    if Process.whereis(Ixway.Gateway.Registry), do: Ixway.Gateway.Registry.reload()
    :ok
  end

  defp apply_change(_key), do: :ok

  defp attach_catalogue_status(setting, "gateway.topology"),
    do: Map.put(setting, :catalogue, GatewayConfig.catalogue_status())

  defp attach_catalogue_status(setting, _key), do: setting

  defp attach_catalogue_status_result({:ok, setting}, key),
    do: {:ok, attach_catalogue_status(setting, key)}

  defp attach_catalogue_status_result(error, _key), do: error
end
