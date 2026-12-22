defmodule Ixway.Gateway.IntentResolution do
  @moduledoc """
  Selects the routing profile a key's request names or inherits, before any
  strategy ranks targets. The gateway and automatic batch admission use the
  same decision about mapping consent, project ownership and unknown models.
  """
  require Logger
  alias Ixway.Gateway.{Key, Registry, RequestedClass, RoutingPolicy}
  alias Ixway.Operator.Settings

  @doc "Selects a direct, mapped or inherited profile in the key's project before ranking."
  @spec resolve(model :: String.t(), key :: map()) ::
          {:ok, map()} | {:error, {:unknown_model, String.t()}}
  def resolve("ixway-intelligence/" <> _, _key), do: direct()

  def resolve(model, key) do
    case Registry.intent_for(model, key.project_id) do
      {:ok, intent} -> {:ok, %{intent: intent, mapped_by: nil}}
      :error -> imposed(model, key)
    end
  end

  # Observe-only keys may name a profile, but never inherit a mapping or a
  # default. A profile another project owns is a plain model to this key.
  defp imposed(model, key) do
    if Key.observe_only?(key) do
      direct()
    else
      case Registry.mapped_intent(model, key.intent_mapping_patterns || []) do
        {:ok, intent, mapping} -> {:ok, %{intent: intent, mapped_by: mapping.id}}
        :error -> default(model, RoutingPolicy.default_for(key))
      end
    end
  end

  defp default(_model, :none), do: direct()

  # An alias outranks any imposed default, including an organization override.
  defp default(model, {:ok, default}) do
    with :error <- Registry.model_alias(model),
         {:ok, intent} <- configured_intent(default) do
      apply_default(model, intent, default)
    else
      _ -> direct()
    end
  end

  # A known class is the floor under an imposed default. An unknown class
  # instead falls under the installation's unknown-model posture (ADR-0083).
  defp apply_default(model, intent, default) do
    case RequestedClass.of(model) do
      :unknown ->
        if Settings.value!("routing.unknown_model") == "known_only" do
          {:error, {:unknown_model, model}}
        else
          {:ok,
           %{
             intent: nil,
             mapped_by: nil,
             constraints: nil,
             via: :unknown_model_fail_open,
             policy: default.policy
           }}
        end

      class ->
        {:ok,
         %{
           intent: intent,
           mapped_by: nil,
           requested_class: class,
           via: default.level,
           policy: default.policy
         }}
    end
  end

  defp direct, do: {:ok, %{intent: nil, mapped_by: nil, constraints: nil}}

  defp configured_intent(default) do
    case Registry.intent(default.intent) do
      {:ok, intent} -> {:ok, intent}
      :error -> warn_unknown_default_intent(default)
    end
  end

  # Fail open: a typo in an admin field must not take a whole unit's traffic
  # down, so the request falls through to the model the client named.
  # `mix ixway.audit`'s dangling-default finding is the durable signal
  # (ADR-0086 decision 6); this line is only the first warning.
  #
  # Warned once per node per *name*, not per key or per request. The hot path
  # cannot afford a line per request, and the marker must not grow with the
  # keys that inherit one typo — so the set is bounded by the distinct strings
  # someone typed, and the marker is an ETS insert rather than a
  # `:persistent_term` write, which would GC-scan globally on every new entry.
  defp warn_unknown_default_intent(default) do
    if Registry.warn_once?({:unknown_default_intent, default.intent}) do
      Logger.warning(
        "ixway: #{subject_label(default.level)} #{default.subject_id} declares default_intent " <>
          "#{inspect(default.intent)}, which no configured intent matches — routing the " <>
          "client's own model instead"
      )
    end

    :error
  end

  defp subject_label(:key_default_intent), do: "virtual key"
  defp subject_label(:principal_default_intent), do: "principal"
  defp subject_label(:unit_default_intent), do: "org unit"
  defp subject_label(:project_default_intent), do: "project"
end
