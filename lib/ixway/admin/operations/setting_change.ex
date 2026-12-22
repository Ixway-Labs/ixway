defmodule Ixway.Admin.Operations.SettingChange do
  @moduledoc """
  Change one plain setting outside privacy, sign-in, topology, secret or egress references, tariffs and JSON settings.

  Tier 1. See `Ixway.Admin.Operation`.

  `plannable?/1` is the list a plan may touch (ADR-0281 decisions 5 and 7).
  `exclusion/1` names why a declared key is outside it for every installation;
  on top of that a key is refused while the environment sets it, or while a
  managed installation hides or locks it.

  The write is `Ixway.Operator.Settings.put_checked/5` (or `reset_checked/4`)
  with source `"mcp"`, fenced on the setting's edit revision: the same checked
  write, review text (`Ixway.Operator.SettingPresentation`) and refusal words
  (`Ixway.Operator.Refusal`) the Configure pages use.
  """
  @behaviour Ixway.Admin.Operation

  alias Ixway.Access
  alias Ixway.Admin.Operations.SettingDocument
  alias Ixway.Operator.{Refusal, SettingPresentation, Settings}

  @document_types [
    :json_object,
    :json_list,
    :gateway_topology,
    :family_list,
    :nullable_pinned_revision
  ]
  @egress_urls ~w(extract.base_url extract.gateway_url execution.export_endpoint metrics.otlp_endpoint)
  # Where model weights come from and land on the host: an egress and a
  # filesystem reference, not a tuning value.
  @host_references ~w(intel.model_repo intel.cache_dir intel.params_filename)
  @excluded_keys ~w(gateway.topology pricing.tariffs routing.tariff_sources)

  @typedoc "Why a declared setting is outside what a plan may change."
  @type exclusion ::
          :unknown
          | :privacy
          | :sign_in
          | :topology
          | :tariffs
          | :secret
          | :egress_url
          | :host_reference
          | :document

  @impl true
  def kind, do: "setting.change"

  @impl true
  def tier, do: 1

  @impl true
  def summary,
    do:
      ~s(Change one plain setting: {"key", "value"}, or {"key", "reset": true} to go back ) <>
        "to the default. Privacy, sign-in, topology, secret, egress-URL, tariff and JSON " <>
        "settings are not available."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "key" => %{
          "type" => "string",
          "description" => "The setting key, such as shaping.enabled."
        },
        "value" => %{
          "description" => "The new value, as the setting's type accepts it.",
          "type" => ["string", "number", "integer", "boolean", "array", "null"]
        },
        "reset" => %{
          "type" => "boolean",
          "description" => "true to reset the setting to its default instead of setting a value."
        }
      },
      "required" => ["key"],
      "additionalProperties" => false
    }

  @doc """
  Why `key` is outside what any plan may change, or nil when only the
  installation's own state (environment, managed policy) decides.
  """
  @spec exclusion(key :: term()) :: exclusion() | nil
  def exclusion(key) when is_binary(key) do
    case Enum.find(Settings.definitions(), &(&1.key == key)) do
      nil -> :unknown
      definition -> excluded(definition)
    end
  end

  def exclusion(_key), do: :unknown

  defp excluded(definition) do
    Enum.find_value(
      [
        privacy: &privacy?/1,
        sign_in: &String.starts_with?(&1.key, "security."),
        topology: &(&1.key == "gateway.topology"),
        tariffs: &(&1.key in @excluded_keys),
        secret: &secret?/1,
        egress_url: &(&1.key in @egress_urls or &1.type == :nullable_url),
        host_reference: &(&1.key in @host_references),
        document: &(&1.type in @document_types)
      ],
      fn {reason, test} -> if test.(definition), do: reason end
    )
  end

  defp privacy?(%{key: key}), do: Settings.authority(key) == :configure_privacy

  defp secret?(%{key: key, control: control}),
    do: match?(%{control: :secret}, control) or String.ends_with?(key, "_secret")

  @doc """
  Whether a plan may change `key` on this installation now: not excluded,
  not set by the environment, and visible and unlocked on a managed install.
  """
  @spec plannable?(key :: term()) :: boolean()
  def plannable?(key), do: refusal(key) == nil

  @doc """
  Why a plan may not change `key` on this installation now, as the sentence
  the harness is shown, or nil when it may (`plannable?/1`). `change.restore`
  refuses the same settings with the same words.
  """
  @spec refusal(key :: term()) :: String.t() | nil
  def refusal(key) do
    case exclusion(key) do
      nil -> installation_refusal(key)
      :unknown -> "This version of ixway has no setting #{inspect_key(key)}."
      reason -> excluded_sentence(key, reason)
    end
  end

  @doc """
  Why this installation refuses a plan's change to declared setting `key`
  now, as a sentence: a managed host hides or locks it, or the environment
  sets it. nil when neither. The setting operations that take secret and
  egress references (`mail.configure`, `labeling.configure`) apply it too.
  """
  @spec installation_refusal(key :: String.t()) :: String.t() | nil
  def installation_refusal(key) do
    definition = Enum.find(Settings.definitions(), &(&1.key == key))

    cond do
      not Ixway.ManagedPolicy.visible?(key) or definition.managed_locked ->
        "#{key} is managed by your host, so a plan cannot change it."

      environment_set?(definition) ->
        "#{key} is set by #{definition.env} in the deployment's environment, so it cannot be changed here."

      true ->
        nil
    end
  end

  defp environment_set?(%{env: env}) when is_binary(env), do: System.get_env(env) not in [nil, ""]
  defp environment_set?(_definition), do: false

  defp excluded_sentence(key, :privacy),
    do: "#{key} is a privacy setting; change it in Settings, never through a plan."

  defp excluded_sentence(key, :sign_in),
    do: "#{key} is sign-in policy; change it in Settings › Access, never through a plan."

  defp excluded_sentence(key, :topology),
    do: "#{key} is the topology document; a plan cannot replace it."

  defp excluded_sentence(key, :tariffs),
    do: "#{key} holds tariffs; change prices in Settings › Model Pricing."

  defp excluded_sentence(key, :secret),
    do: "#{key} names a secret; a plan cannot change a secret reference."

  defp excluded_sentence(key, :egress_url),
    do: "#{key} sends data to a URL; a plan cannot change where data goes."

  defp excluded_sentence(key, :host_reference),
    do: "#{key} names where model files come from or are kept; change it in Settings."

  defp excluded_sentence(key, :document) do
    if key in SettingDocument.keys(),
      do: "#{key} is a structured document; plan a setting.document to replace it.",
      else: "#{key} is a structured document; change it in Settings."
  end

  defp inspect_key(key) when is_binary(key), do: "“#{key}”"
  defp inspect_key(_key), do: "with that name"

  @impl true
  def cast(%{"key" => key} = args) when is_binary(key) do
    with :ok <- known_keys(args),
         nil <- static_refusal(key) do
      cast_value(key, args)
    else
      {:error, _message} = error -> error
      message when is_binary(message) -> {:error, message}
    end
  end

  def cast(_args), do: {:error, "Name the setting as \"key\"."}

  defp known_keys(args) do
    case Map.keys(args) -- ~w(key value reset) do
      [] -> :ok
      extra -> {:error, "Unknown arguments: #{Enum.join(Enum.sort(extra), ", ")}."}
    end
  end

  defp static_refusal(key) do
    case exclusion(key) do
      nil -> nil
      :unknown -> "This version of ixway has no setting #{inspect_key(key)}."
      reason -> excluded_sentence(key, reason)
    end
  end

  defp cast_value(key, %{"reset" => true} = args) do
    if Map.has_key?(args, "value"),
      do: {:error, "Pass either \"value\" or \"reset\": true, not both."},
      else: {:ok, %{"key" => key, "reset" => true}}
  end

  defp cast_value(_key, %{"reset" => reset}) when reset != false,
    do: {:error, "\"reset\" must be true or false."}

  defp cast_value(key, %{"value" => raw}) do
    case Settings.cast(key, raw) do
      {:ok, value} ->
        {:ok, %{"key" => key, "value" => canonical(value)}}

      {:error, {:expected_one_of, allowed}} ->
        {:error, "#{key}: choose one of #{Enum.join(allowed, ", ")}."}

      {:error, reason} ->
        {:error, "#{key}: #{Refusal.sentence(reason)}."}
    end
  end

  defp cast_value(_key, _args), do: {:error, "Pass \"value\", or \"reset\": true."}

  defp canonical(:infinity), do: "infinity"
  defp canonical(value), do: value

  @impl true
  def may_plan?(scope) do
    Settings.definitions()
    |> Enum.filter(&(excluded(&1) == nil))
    |> Enum.map(&Settings.effective_authority(scope, Settings.authority(&1.key)))
    |> Enum.uniq()
    |> Enum.any?(&Access.permitted_for?(scope, &1, nil))
  end

  @impl true
  def permitted?(scope, %{"key" => key}) do
    exclusion(key) == nil and
      Access.permitted_for?(
        scope,
        Settings.effective_authority(scope, Settings.authority(key)),
        nil
      )
  end

  def permitted?(_scope, _params), do: false

  @impl true
  def describe(_scope, %{"key" => key} = params) do
    with nil <- refusal(key),
         {:ok, value} <- staged(params) do
      setting = setting(key)

      {:ok,
       %{
         label: if(value == :reset, do: "Reset setting", else: "Change setting"),
         target: "#{setting.label} (#{key})",
         before: SettingPresentation.before_text(setting),
         after: SettingPresentation.after_text(setting, value),
         consequences: SettingPresentation.review_consequences(setting, value),
         fence: Settings.revision(key),
         egress: []
       }}
    else
      message when is_binary(message) -> {:error, message}
      {:error, message} -> {:error, message}
    end
  end

  def describe(_scope, _params), do: {:error, "Name the setting as \"key\"."}

  defp staged(%{"reset" => true}), do: {:ok, :reset}

  defp staged(%{"key" => key, "value" => raw}) do
    case Settings.cast(key, raw) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, "#{key}: #{Refusal.sentence(reason)}."}
    end
  end

  defp setting(key) do
    definition = Enum.find(Settings.definitions(), &(&1.key == key))
    {:ok, resolved} = Settings.resolve(key)
    Map.merge(definition, resolved)
  end

  @impl true
  def apply(scope, %{"key" => key} = params, fence) when is_integer(fence) do
    with nil <- refusal(key),
         {:ok, value} <- staged(params),
         {:ok, _resolved} <- scope |> write(key, value, fence) |> refused(key) do
      setting = setting(key)

      {:ok,
       %{
         summary:
           if(value == :reset,
             do: "#{setting.label} reset to its default",
             else: "#{setting.label} set to #{SettingPresentation.after_text(setting, value)}"
           )
       }}
    else
      message when is_binary(message) -> {:error, message}
      {:error, message} -> {:error, message}
    end
  end

  def apply(_scope, _params, _fence), do: {:error, "The plan's fence is not a setting revision."}

  defp refused({:ok, _} = ok, _key), do: ok

  defp refused({:error, :stale_revision}, key),
    do: {:error, "#{key} changed after this plan was made; propose the plan again."}

  defp refused({:error, reason}, key),
    do: {:error, "#{key} was not changed: #{Refusal.sentence(reason)}."}

  defp write(scope, key, :reset, fence), do: Settings.reset_checked(scope, key, fence, "mcp")
  defp write(scope, key, value, fence), do: Settings.put_checked(scope, key, value, fence, "mcp")
end
