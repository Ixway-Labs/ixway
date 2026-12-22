defmodule Ixway.Operator.GatewayEditor do
  @moduledoc """
  Small structured edits over the complete topology document.

  Unedited fields survive unchanged. The existing whole-document validator
  still decides whether a proposal can be saved; this module never writes or
  swaps routing state. Advanced topology remains available for every option.
  """

  alias Ixway.Capabilities.PerformanceManifest
  alias Ixway.Fleet.Calibration
  alias Ixway.Gateway.{Backend, CodexAccounts, ReasoningDefaults}
  alias Ixway.Operator.{GatewayConfig, ModelDiscovery, ProviderAuth}
  alias Ixway.Providers.CloudflareWorkersAI
  alias Ixway.Security.CredentialEnv

  @identity_fields ~w(location resource_group resource_authority replica_group deployment_revision max_parallel)
  @hardware_fields ~w(idle_watts peak_watts usd_per_kwh capital_usd amortization_months)
  @profile_fields ~w(revision quantization context_tokens prefill_tps decode_tps load_ms source_ref)
  # An edit changes only the connection fields it sends.
  @connection_fields ~w(label provider dialect engine base_url api_prefix transport_provider models)

  @doc "Edits a connection while retaining advanced fields and, by default, its credential."

  @spec save_backend(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def save_backend(document, %{"original_id" => original} = params) when original != "" do
    existing = Enum.find(Map.get(document, "backends", []), &(&1["id"] == original))

    if existing && text(params, "id") == original do
      update_backend(document, params, existing, original)
    else
      {:error, "The connection no longer exists or its ID changed. Reload Backends."}
    end
  end

  def save_backend(document, params), do: add_backend(document, params)

  @doc "Removes an unreferenced connection and its model declarations."
  @spec delete_backend(map(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def delete_backend(document, id) when is_binary(id) do
    backends = Map.get(document, "backends", [])

    references =
      for kind <- ~w(aliases intents),
          route <- Map.get(document, kind, []),
          Enum.any?(Map.get(route, "targets", []), &(&1["backend"] == id)),
          do: route["name"]

    cond do
      not Enum.any?(backends, &(&1["id"] == id)) ->
        {:error, "Backend #{id} no longer exists. Reload Backends."}

      references != [] ->
        {:error,
         "Backend #{id} is used by #{Enum.join(references, ", ")}. Remove it from those routing profiles before deleting it."}

      true ->
        document
        |> Map.put("backends", Enum.reject(backends, &(&1["id"] == id)))
        |> Map.update("subscription_owners", %{}, &Map.delete(&1, id))
        |> Map.update("declared_capabilities", [], fn declarations ->
          Enum.reject(declarations, &(&1["backend"] == id))
        end)
        |> Map.update("model_cards", [], fn cards ->
          Enum.reject(cards, &(&1["backend"] == id))
        end)
        |> GatewayConfig.validate()
    end
  end

  def delete_backend(_document, _id), do: {:error, "Choose a backend to delete."}

  @doc "Changes backend admission without deleting its routes or credentials."
  @spec backend_lifecycle(map(), {String.t(), String.t()}) :: {:ok, map()} | {:error, String.t()}
  def backend_lifecycle(document, {id, lifecycle})
      when lifecycle in ~w(ready draining disabled) do
    backends = Map.get(document, "backends", [])

    if Enum.any?(backends, &(&1["id"] == id)) do
      document
      |> Map.put(
        "backends",
        Enum.map(backends, &put_lifecycle(&1, id, lifecycle))
      )
      |> GatewayConfig.validate()
    else
      {:error, "Backend #{id} no longer exists. Reload Backends."}
    end
  end

  def backend_lifecycle(_, _), do: {:error, "Choose ready, draining or disabled."}

  defp put_lifecycle(%{"id" => id} = backend, id, lifecycle),
    do: Map.put(backend, "lifecycle", lifecycle)

  defp put_lifecycle(backend, _id, _lifecycle), do: backend

  defp update_backend(document, params, existing, original) do
    with {:ok, params} <- account_endpoint(params),
         {:ok, auth} <- edited_auth(params, existing) do
      updated =
        existing
        |> merge_connection_fields(params)
        |> Map.put("auth", auth)
        |> merge_identity_fields(params)
        |> structured_options(params, existing)
        |> put_subscription(params)

      document
      |> Map.put(
        "backends",
        Enum.map(document["backends"], fn backend ->
          replace_backend(backend, original, updated)
        end)
      )
      |> declare_models(updated, params)
      |> GatewayConfig.validate()
    end
  end

  defp edited_auth(params, %{"credentials" => [_ | _]} = existing) do
    if Map.get(params, "auth", "keep") == "keep" and params["auth_scheme"] in [nil, ""],
      do: {:ok, existing["auth"]},
      else:
        {:error,
         "This backend uses a credential pool. Edit its entries in advanced topology settings."}
  end

  defp edited_auth(params, existing) do
    if Map.get(params, "auth", "keep") == "keep",
      do: kept_auth(existing["auth"], Map.merge(existing, params)),
      else: auth(Map.merge(existing, params))
  end

  defp kept_auth(%{} = credential, %{"auth_scheme" => scheme} = params)
       when is_binary(scheme) and scheme != "" do
    with {:ok, type} <- ProviderAuth.scheme(params),
         do: {:ok, Map.put(credential, "type", type)}
  end

  defp kept_auth(credential, _params), do: {:ok, credential}

  defp merge_connection_fields(backend, params) do
    Enum.reduce(@connection_fields, backend, fn field, current ->
      if Map.has_key?(params, field),
        do: Map.put(current, field, connection_field(params, field)),
        else: current
    end)
  end

  defp connection_field(params, "models"),
    do:
      params
      |> text("models")
      |> String.split([",", "\n"], trim: true)
      |> Enum.map(&String.trim/1)

  defp connection_field(params, "engine"), do: text(params, "engine")
  defp connection_field(params, field), do: optional(params, field)

  defp put_subscription(backend, %{"subscription_policy" => policy}),
    do: Map.put(backend, "subscription", policy)

  defp put_subscription(backend, %{"subscription_quota" => _} = params) do
    config =
      case subscription(params) do
        nil -> nil
        config -> Map.merge(backend["subscription"] || %{}, config)
      end

    Map.put(backend, "subscription", config)
  end

  defp put_subscription(backend, _params), do: backend

  @doc "Edits only the supplied facts for one model deployment; blank fields remove a fact."
  @spec save_model_profile(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def save_model_profile(document, params) do
    id = text(params, "backend")
    model = text(params, "model")
    backend = Enum.find(Map.get(document, "backends", []), &(&1["id"] == id))

    cond do
      is_nil(backend) -> {:error, "Choose an existing backend."}
      model == "" or String.contains?(model, "*") -> {:error, "Choose an exact model ID."}
      true -> put_model_profile(document, backend, model, params)
    end
  end

  @doc "Revalidates a reviewed measurement import against the durable deployment before saving."
  @spec save_calibration(map(), map(), String.t() | nil) :: {:ok, map()} | {:error, String.t()}
  def save_calibration(document, measurement, expected_review \\ nil) do
    with {:ok, proposal} <- Calibration.propose(measurement),
         {:ok, backend, model} <- calibration_target(document, proposal),
         :ok <-
           reviewed?(document, [%{"backend" => backend["id"], "model" => model}], expected_review),
         runtime <- backend |> GatewayConfig.runtime_backend!() |> Backend.from_config!(),
         %{state: :current} <- Calibration.status(proposal["profile"], runtime, model) do
      profiles = Map.put(backend["model_profiles"] || %{}, model, proposal["profile"])
      updated = Map.put(backend, "model_profiles", profiles)

      document
      |> Map.update!(
        "backends",
        &Enum.map(&1, fn current -> replace_backend(current, backend["id"], updated) end)
      )
      |> GatewayConfig.validate()
    else
      {:error, _} = error -> error
      _ -> {:error, "The deployment changed or measurements expired. Review a fresh calibration."}
    end
  end

  defp calibration_target(document, proposal) do
    identity = proposal["identity"]
    backend = Enum.find(document["backends"] || [], &(&1["id"] == identity["backend_id"]))
    model = identity["model"]

    if backend && model in (backend["models"] || []),
      do: {:ok, backend, model},
      else: {:error, "Calibration requires an existing, explicitly inventoried model deployment."}
  end

  @doc "Reviews external quality evidence again against locked inventory, retaining ordinary policy gates."
  @spec save_performance_manifest(map(), map(), String.t() | nil) ::
          {:ok, map()} | {:error, String.t()}
  def save_performance_manifest(document, manifest, expected_review \\ nil) do
    with {:ok, proposal} <- PerformanceManifest.review(manifest, document),
         :ok <- reviewed?(document, proposal["approved_targets"], expected_review) do
      evidence =
        Map.take(proposal, ~w(schema_version generation source_ref evaluated_at expires_at))

      bindings = Map.new(proposal["models"], &{{&1["backend"], &1["model"]}, &1})

      declarations =
        Enum.map(document["declared_capabilities"], fn row ->
          put_performance_evidence(row, bindings[{row["backend"], row["model"]}], evidence)
        end)

      document |> Map.put("declared_capabilities", declarations) |> GatewayConfig.validate()
    end
  end

  defp put_performance_evidence(row, nil, _evidence), do: row

  defp put_performance_evidence(row, binding, evidence) do
    row
    |> Map.put("class", binding["class"])
    |> Map.put("performance_evidence", Map.merge(evidence, binding["evidence"]))
  end

  @doc "Opaque revision of the affected deployment and declarations for an operator review."
  @spec review_revision(map(), [map()]) :: String.t()
  def review_revision(document, targets) do
    targets
    |> Enum.map(&{&1["backend"], &1["model"]})
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(fn {id, model} ->
      backend = Enum.find(document["backends"] || [], &(&1["id"] == id)) || %{}

      declaration =
        Enum.find(
          document["declared_capabilities"] || [],
          &(&1["backend"] == id and &1["model"] == model)
        )

      {id, model,
       Map.take(
         backend,
         ~w(id engine location provider dialect transport_provider provider_options auth credentials codex_account_id subscription base_url resource_group resource_authority replica_group deployment_revision telemetry max_parallel models)
       ), get_in(backend, ["model_profiles", model]), declaration}
    end)
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp reviewed?(_document, _targets, nil), do: :ok

  defp reviewed?(document, targets, expected) do
    if review_revision(document, targets) == expected,
      do: :ok,
      else:
        {:error,
         "Deployment facts or model declarations changed since review. Review again before saving."}
  end

  defp put_model_profile(document, backend, model, params),
    do: document |> apply_model_profile(backend, model, params) |> GatewayConfig.validate()

  defp apply_model_profile(document, backend, model, params) do
    profiles = backend["model_profiles"] || %{}

    profile =
      Enum.reduce(@profile_fields, profiles[model] || %{}, &put_profile_fact(&1, &2, params))

    profile =
      if params["clear_calibration"] in [true, "true"],
        do: Map.delete(profile, "calibration"),
        else: profile

    profiles =
      if profile == %{}, do: Map.delete(profiles, model), else: Map.put(profiles, model, profile)

    updated = Map.put(backend, "model_profiles", profiles)

    Map.update!(
      document,
      "backends",
      &Enum.map(&1, fn current -> replace_backend(current, backend["id"], updated) end)
    )
  end

  @doc """
  Applies a page's staged model changes to one document: whether each model is
  enabled, its quality class, its capabilities, its deployment facts and its
  settings. Each change names a `backend` and `model` and carries only the
  fields it changes (`enabled`, `class`, `capabilities`, `profile`,
  `settings`).

  `settings` (ADR-0272) holds `max_in_flight`, `reasoning_effort`, `thinking`
  (`enabled` or `disabled`) and `thinking_budget`; a blank value clears one.
  Only the reasoning controls the bundled catalogue lists for the model are
  accepted.

  Enabling adds the id to the backend's literal `models` list; a backend that
  follows its catalogue already serves every catalogue id. Disabling one model
  on a catalogue-following backend turns its list literal, so models the
  catalogue adds later are not served. A backend keeps at least one model:
  an empty list would mean "follow the catalogue", the opposite of disabling.
  """
  @spec save_model_specs(map(), [map()]) :: {:ok, map()} | {:error, String.t()}
  def save_model_specs(document, changes) when is_list(changes) and changes != [] do
    Enum.reduce_while(changes, {:ok, document}, fn change, {:ok, current} ->
      case model_spec(current, change) do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
    |> validate_models()
  end

  def save_model_specs(_document, _changes), do: {:error, "Stage at least one model change."}

  defp model_spec(document, change) do
    id = text(change, "backend")
    model = text(change, "model")
    backend = Enum.find(Map.get(document, "backends", []), &(&1["id"] == id))

    cond do
      is_nil(backend) ->
        {:error, "#{id} no longer exists. Reload Providers & Models."}

      model == "" or String.contains?(model, "*") ->
        {:error, "Choose an exact model ID, not a wildcard."}

      Map.has_key?(change, "class") and
          text(change, "class") not in ["", "light", "standard", "frontier"] ->
        {:error, "Choose Light, Standard, Frontier or no quality class for #{model}."}

      error = settings_error(backend, model, change) ->
        {:error, error}

      true ->
        with {:ok, document} <- put_enabled(document, backend, model, change) do
          backend = Enum.find(document["backends"], &(&1["id"] == id))

          document
          |> put_declaration(backend, model, change)
          |> put_staged_profile(backend, model, change)
          |> put_staged_settings(id, model, change)
          |> put_staged_card(backend, model, change)
        end
    end
  end

  defp put_staged_profile(document, backend, model, %{"profile" => %{} = profile}),
    do: apply_model_profile(document, backend, model, profile)

  defp put_staged_profile(document, _backend, _model, _change), do: document

  # ── Model settings (ADR-0272) ──

  @setting_fields ~w(max_in_flight reasoning_effort thinking thinking_budget)

  defp settings_error(backend, model, %{"settings" => %{} = settings}) do
    merged = merged_settings(backend, model, settings)
    options = ReasoningDefaults.options(backend["provider"], model)

    Enum.find(
      [
        positive_setting(merged["max_in_flight"], "Max in flight for #{model}"),
        merged["reasoning_effort"] not in [nil | options.efforts] &&
          "#{model} does not list reasoning effort #{merged["reasoning_effort"]} in the catalogue.",
        merged["thinking"] not in [nil | options.thinking] &&
          "#{model} does not list extended thinking #{merged["thinking"]} in the catalogue.",
        (merged["thinking"] == "enabled" and
           not (is_integer(merged["thinking_budget"]) and
                  merged["thinking_budget"] >= options.min_budget)) &&
          "The thinking budget for #{model} must be a whole number of at least #{options.min_budget} tokens."
      ],
      &is_binary/1
    )
  end

  defp settings_error(_backend, _model, _change), do: nil

  defp positive_setting(nil, _label), do: nil

  defp positive_setting(value, label) do
    if is_integer(value) and value in 1..1_000_000,
      do: nil,
      else: "#{label} must be a whole number from 1."
  end

  # The model's stored settings with the change's fields over them; a blank
  # field clears, and a budget means nothing unless thinking is on.
  defp merged_settings(backend, model, settings) do
    current = get_in(backend, ["model_settings", model]) || %{}

    merged =
      Enum.reduce(@setting_fields, current, fn field, acc ->
        if Map.has_key?(settings, field),
          do: put_setting(acc, field, setting_value(settings, field)),
          else: acc
      end)

    if merged["thinking"] == "enabled", do: merged, else: Map.delete(merged, "thinking_budget")
  end

  defp put_setting(settings, field, nil), do: Map.delete(settings, field)
  defp put_setting(settings, field, value), do: Map.put(settings, field, value)

  defp setting_value(settings, field) when field in ~w(max_in_flight thinking_budget),
    do: settings |> optional(field) |> integer_field()

  defp setting_value(settings, field), do: optional(settings, field)

  defp put_staged_settings(document, id, model, %{"settings" => %{} = settings}) do
    backend = Enum.find(document["backends"], &(&1["id"] == id))
    merged = merged_settings(backend, model, settings)
    all = Map.get(backend, "model_settings") || %{}
    all = if merged == %{}, do: Map.delete(all, model), else: Map.put(all, model, merged)

    updated =
      if all == %{},
        do: Map.delete(backend, "model_settings"),
        else: Map.put(backend, "model_settings", all)

    Map.update!(
      document,
      "backends",
      &Enum.map(&1, fn current -> replace_backend(current, id, updated) end)
    )
  end

  defp put_staged_settings(document, _id, _model, _change), do: document

  defp put_enabled(
         document,
         %{"codex_account_id" => id} = backend,
         model,
         %{"enabled" => _} = change
       )
       when is_binary(id) do
    case CodexAccounts.get(id) do
      %{policy: %{"model_selection" => "all"}} ->
        {:error,
         "This ChatGPT account follows all available models. Choose Selected models in Edit account policy to change its list."}

      _ ->
        put_enabled_model(document, backend, model, change)
    end
  end

  defp put_enabled(document, backend, model, %{"enabled" => _} = change),
    do: put_enabled_model(document, backend, model, change)

  defp put_enabled(document, _backend, _model, _change), do: {:ok, document}

  defp put_enabled_model(document, %{"id" => id} = backend, model, %{"enabled" => enabled}) do
    enabled? = enabled in [true, "true"]
    listed = backend["models"] || []

    models =
      case {enabled?, listed} do
        {true, []} -> if model in catalogue(backend), do: [], else: [model]
        {true, listed} -> Enum.uniq(listed ++ [model])
        {false, []} -> catalogue(backend) -- [model]
        {false, listed} -> listed -- [model]
      end

    if models == [] and not enabled? do
      {:error,
       "#{model} is the only model #{id} serves. Disable the provider instead of its last model."}
    else
      updated = Map.put(backend, "models", models)

      updated = select_model_list(updated)

      {:ok,
       Map.update!(
         document,
         "backends",
         &Enum.map(&1, fn current -> replace_backend(current, id, updated) end)
       )}
    end
  end

  defp select_model_list(%{"subscription" => %{}} = backend),
    do: put_in(backend, ["subscription", "model_selection"], "selected")

  defp select_model_list(backend), do: backend

  # Keeping the catalogue's description of a model that has none yet.
  defp put_staged_card(document, backend, model, %{"model_card" => keep})
       when keep in [true, "true"] do
    with :ok <- missing_model_card(document, backend["id"], model),
         card when is_map(card) <- model_suggestion(backend, model)[:model_card] do
      {:ok, replace_model_card(document, backend["id"], model, card)}
    else
      nil -> {:error, "No catalogue description is available for #{model}."}
      {:error, _} = error -> error
    end
  end

  defp put_staged_card(document, _backend, _model, _change), do: {:ok, document}

  # What a backend serves when its list is empty: its provider's catalogue.
  defp catalogue(backend) do
    runtime = GatewayConfig.to_runtime!(%{"backends" => [Map.put(backend, "models", [])]})
    runtime[:backends] |> hd() |> Backend.from_config!() |> Backend.served_models()
  end

  defp put_declaration(document, backend, model, change)
       when is_map_key(change, "class") or is_map_key(change, "capabilities") do
    declarations = Map.get(document, "declared_capabilities", [])
    existing = Enum.find(declarations, &(&1["backend"] == backend["id"] and &1["model"] == model))

    class =
      if Map.has_key?(change, "class"),
        do: optional(change, "class"),
        else: existing && existing["class"]

    descriptor = %{
      "backend" => backend["id"],
      "model" => model,
      "class" => class,
      "capabilities" => model_capabilities(change, existing, backend, model)
    }

    descriptor =
      if existing && existing["class"] == class && existing["performance_evidence"],
        do: Map.put(descriptor, "performance_evidence", existing["performance_evidence"]),
        else: descriptor

    retained =
      Enum.reject(declarations, &(&1["backend"] == backend["id"] and &1["model"] == model))

    Map.put(document, "declared_capabilities", retained ++ [descriptor])
  end

  defp put_declaration(document, _backend, _model, _change), do: document

  defp put_profile_fact(field, profile, params) do
    if Map.has_key?(params, field),
      do: put_profile_value(profile, field, profile_value(params, field)),
      else: profile
  end

  defp put_profile_value(profile, field, nil), do: Map.delete(profile, field)
  defp put_profile_value(profile, field, value), do: Map.put(profile, field, value)

  defp profile_value(params, "context_tokens"),
    do: params |> optional("context_tokens") |> integer_field()

  defp profile_value(params, field) when field in ~w(prefill_tps decode_tps load_ms),
    do: numeric_field(params, field, nil)

  defp profile_value(params, field), do: optional(params, field)

  defp replace_backend(%{"id" => id}, id, updated), do: updated
  defp replace_backend(backend, _, _), do: backend

  @doc "Applies a reviewed model selection atomically to the same topology document."
  @spec save_models(map(), [map()]) :: {:ok, map()} | {:error, String.t()}
  def save_models(document, models) when is_list(models) and models != [] do
    Enum.reduce_while(models, {:ok, document}, fn params, {:ok, current} ->
      case build_model(current, params) do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
    |> validate_models()
  end

  def save_models(_document, _models), do: {:error, "Select at least one model."}

  defp validate_models({:ok, document}), do: GatewayConfig.validate(document)
  defp validate_models(error), do: error

  @doc "Adds a concrete model or updates its declared class/capabilities on a connection."
  @spec save_model(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def save_model(document, params), do: build_model(document, params) |> validate_models()

  defp build_model(document, params) do
    backend_id = text(params, "backend")
    model = text(params, "model")
    backends = Map.get(document, "backends", [])

    cond do
      not Enum.any?(backends, &(&1["id"] == backend_id)) ->
        {:error, "Choose an existing backend."}

      model == "" or String.contains?(model, "*") ->
        {:error, "Enter an exact model ID, not a wildcard."}

      text(params, "class") not in ["", "light", "standard", "frontier"] ->
        {:error, "Choose the model's declared quality class."}

      true ->
        {:ok, put_model(document, params, backend_id, model)}
    end
  end

  defp put_model(document, params, backend_id, model) do
    existing =
      Enum.find(
        document["declared_capabilities"] || [],
        &(&1["backend"] == backend_id and &1["model"] == model)
      )

    backend = Enum.find(document["backends"], &(&1["id"] == backend_id))

    descriptor = %{
      "backend" => backend_id,
      "model" => model,
      "class" => optional(params, "class"),
      "capabilities" =>
        model_capabilities(
          params,
          existing,
          backend,
          model
        )
    }

    descriptor =
      if existing && existing["class"] == descriptor["class"] && existing["performance_evidence"],
        do: Map.put(descriptor, "performance_evidence", existing["performance_evidence"]),
        else: descriptor

    declarations =
      Enum.reject(
        Map.get(document, "declared_capabilities", []),
        &(&1["backend"] == backend_id and &1["model"] == model)
      )

    backends =
      Enum.map(document["backends"], fn backend ->
        if backend["id"] == backend_id,
          do: Map.update(backend, "models", [model], &Enum.uniq(&1 ++ [model])),
          else: backend
      end)

    document
    |> Map.put("backends", backends)
    |> Map.put("declared_capabilities", declarations ++ [descriptor])
    |> put_model_card(params, backend, model)
  end

  # Description snapshots never enter capability descriptors: importing one
  # must not turn unknown technical features into declared routing constraints.
  defp put_model_card(document, params, backend, model) do
    cards = Map.get(document, "model_cards", [])
    existing = Enum.find(cards, &(&1["backend"] == backend["id"] and &1["model"] == model))

    cond do
      Map.has_key?(params, "model_card") ->
        replace_model_card(document, backend["id"], model, params["model_card"])

      is_map(existing) ->
        document

      true ->
        case model_suggestion(backend, model)[:model_card] do
          nil -> document
          card -> replace_model_card(document, backend["id"], model, card)
        end
    end
  end

  defp replace_model_card(document, backend, model, card) do
    retained =
      Enum.reject(Map.get(document, "model_cards", []), fn row ->
        row["backend"] == backend and row["model"] == model
      end)

    Map.put(
      document,
      "model_cards",
      retained ++ [%{"backend" => backend, "model" => model, "card" => card}]
    )
  end

  @doc "Imports a missing catalog card against the current topology without changing capability claims."
  @spec import_model_card(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def import_model_card(document, params) do
    id = text(params, "backend")
    model = text(params, "model")

    with {:ok, backend} <- card_backend(document, id),
         :ok <- card_model(backend, model),
         :ok <- missing_model_card(document, id, model),
         card when is_map(card) <- model_suggestion(backend, model)[:model_card] do
      document |> replace_model_card(id, model, card) |> GatewayConfig.validate()
    else
      nil -> {:error, "No catalog description is available for this exact model."}
      {:error, _} = error -> error
    end
  end

  defp card_backend(document, id) do
    case Enum.find(document["backends"] || [], &(&1["id"] == id)) do
      nil -> {:error, "Choose an existing backend."}
      backend -> {:ok, backend}
    end
  end

  defp card_model(backend, model) do
    if model == "" or String.contains?(model, "*") or not serves_model?(backend, model),
      do: {:error, "Import the model on this backend before importing its model card."},
      else: :ok
  end

  defp missing_model_card(document, id, model) do
    existing =
      Enum.find(document["model_cards"] || [], &(&1["backend"] == id and &1["model"] == model))

    if existing && existing["card"],
      do:
        {:error,
         "This model already has a card. Reload Backends to review the saved description."},
      else: :ok
  end

  defp serves_model?(backend, model) do
    runtime = GatewayConfig.to_runtime!(%{"backends" => [backend]})
    runtime[:backends] |> hd() |> Backend.from_config!() |> Backend.serves?(model)
  end

  defp model_suggestion(backend, model),
    do:
      ModelDiscovery.suggestion(
        %{provider: backend["provider"], base_url: backend["base_url"]},
        model
      )

  # Omission means retain an override or start from exact model metadata.
  # An explicit empty list remains an intentional declaration of no features.
  defp model_capabilities(params, existing, backend, model) do
    Map.get_lazy(params, "capabilities", fn ->
      if existing,
        do: existing["capabilities"] || [],
        else: model_suggestion(backend, model).capabilities
    end)
  end

  @doc "Adds a new backend to the draft after checking its ID, account endpoint and authentication settings."
  @spec add_backend(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def add_backend(document, params) do
    id = text(params, "id")
    backends = Map.get(document, "backends", [])

    if Enum.any?(backends, &(&1["id"] == id)) do
      {:error, "That backend ID already exists. Choose Edit backend on its row."}
    else
      with {:ok, params} <- account_endpoint(params),
           {:ok, auth} <- auth(params) do
        backend = %{
          "id" => id,
          "label" => optional(params, "label"),
          "provider" => optional(params, "provider"),
          "dialect" => optional(params, "dialect"),
          "engine" => text(params, "engine"),
          "base_url" => optional(params, "base_url"),
          "api_prefix" => optional(params, "api_prefix"),
          "transport_provider" => optional(params, "transport_provider"),
          "models" =>
            params
            |> text("models")
            |> String.split([",", "\n"], trim: true)
            |> Enum.map(&String.trim/1),
          "auth" => auth,
          "subscription" => subscription(params)
        }

        backend = merge_identity_fields(backend, params)

        backend = structured_options(backend, params, %{})

        document
        |> Map.put("backends", backends ++ [backend])
        |> declare_models(backend, params)
        |> GatewayConfig.validate()
      end
    end
  end

  defp account_endpoint(%{"provider" => "cloudflare_workers_ai", "account_id" => id} = params)
       when is_binary(id) do
    with {:ok, url} <- CloudflareWorkersAI.endpoint(String.trim(id)),
         do: {:ok, Map.put(params, "base_url", url)}
  end

  defp account_endpoint(params), do: {:ok, params}

  @doc """
  Replaces one routing profile with `profile`, a whole intent object as the
  topology document spells it, or adds it when `original` is nil.

  The profile editor's save (ADR-0249). It writes every field and every
  strategy's options as given, so a profile using any shipped strategy is
  edited without JSON. `expected` is
  `profile_revision/1` of the profile as the editor read it; a profile that
  changed since is refused as `:stale_revision`, while edits to the rest of
  the document do not conflict with it.
  """
  @spec put_profile(document :: map(), change :: map()) :: {:ok, map()} | {:error, term()}
  def put_profile(document, %{"profile" => %{"name" => name} = profile} = change) do
    original = change["original"]
    intents = Map.get(document, "intents", [])
    existing = Enum.find(intents, &(&1["name"] == (original || name)))

    with :ok <- profile_identity(original, name, existing, change["expected"]),
         :ok <- validate_profile_targets(document, profile) do
      GatewayConfig.validate(Map.put(document, "intents", replace_profile(intents, profile)))
    end
  end

  def put_profile(_document, _change), do: {:error, "Name the routing profile."}

  @doc "Deletes one routing profile only at the reviewed revision; validates remaining references."
  @spec delete_profile(document :: map(), change :: map()) :: {:ok, map()} | {:error, term()}
  def delete_profile(document, %{"name" => name, "expected" => expected})
      when is_binary(name) and is_binary(expected) do
    intents = Map.get(document, "intents", [])
    existing = Enum.find(intents, &(&1["name"] == name))

    with :ok <- profile_identity(name, name, existing, expected) do
      GatewayConfig.validate(
        Map.put(document, "intents", Enum.reject(intents, &(&1["name"] == name)))
      )
    end
  end

  def delete_profile(_document, _change), do: {:error, :stale_revision}

  defp profile_identity(nil, name, existing, _expected) when not is_nil(existing),
    do: {:error, "A routing profile named #{name} already exists. Open it from the list."}

  defp profile_identity(nil, _name, nil, _expected), do: :ok

  defp profile_identity(original, name, _existing, _expected) when original != name,
    do: {:error, "A routing profile's name cannot change. Create a new profile instead."}

  defp profile_identity(_original, _name, nil, _expected),
    do: {:error, "The edited profile no longer exists. Reload the page."}

  defp profile_identity(_original, _name, existing, expected) do
    if profile_revision(existing) == expected, do: :ok, else: {:error, :stale_revision}
  end

  defp replace_profile(intents, %{"name" => name} = profile) do
    if Enum.any?(intents, &(&1["name"] == name)),
      do: Enum.map(intents, &if(&1["name"] == name, do: profile, else: &1)),
      else: intents ++ [profile]
  end

  @doc """
  A routing profile's edit revision: a hash of the profile as the document
  stores it, or nil for none. Two readings of one stored profile agree
  whether they came from the stored JSON or the served registry.
  """
  @spec profile_revision(profile :: map() | nil) :: String.t() | nil
  def profile_revision(nil), do: nil

  def profile_revision(profile) when is_map(profile) do
    profile
    |> Jason.encode!()
    |> Jason.decode!()
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  # A refusal names each model that failed and the condition it failed, so
  # the operator can fix the right connection instead of re-reading three
  # rules against every checked box. Targets are spelled the way the form's
  # checkboxes label them.
  defp validate_profile_targets(document, profile) do
    classes = ~w(light standard frontier)
    floor = Enum.find_index(classes, &(&1 == profile["capability"]))
    backends = Map.get(document, "backends", [])
    declarations = Map.get(document, "declared_capabilities", [])

    problems =
      for target <- profile["targets"],
          problem = target_problem(target, backends, declarations, profile, classes, floor),
          do: "#{target["backend"]} / #{target["model"]}: #{problem}."

    case problems do
      [] ->
        :ok

      problems ->
        {:error,
         Enum.join(
           ["These selected models cannot be used by this profile:" | problems],
           "\n"
         )}
    end
  end

  defp target_problem(target, backends, declarations, profile, classes, floor) do
    backend = Enum.find(backends, &(&1["id"] == target["backend"]))

    declared =
      Enum.find_value(declarations, fn declaration ->
        if declaration["backend"] == target["backend"] and declaration["model"] == target["model"],
          do: declaration["class"]
      end)

    connection_problem(backend) || class_problem(declared, classes, floor, profile) ||
      location_problem(backend, profile)
  end

  defp connection_problem(nil), do: "its connection no longer exists; reload Backends"

  defp connection_problem(backend) do
    if not target_auth?(backend),
      do:
        "its connection forwards the client's own credential, and a profile needs one the " <>
          "gateway holds; give the connection a stored credential on Backends"
  end

  # Automatic pools track membership, including new models whose quality is
  # unknown. Router still enforces the declared quality floor before ranking.
  defp class_problem(_declared, _classes, _floor, %{
         "subscription_pool" => %{"model_selection" => "all"}
       }),
       do: nil

  defp class_problem(nil, _classes, _floor, _profile),
    do: "no quality class is declared for it; declare one on Backends"

  defp class_problem(declared, classes, floor, profile) do
    class = Enum.find_index(classes, &(&1 == declared))

    if not class_meets?(class, floor),
      do:
        "declared #{String.capitalize(declared)}, below this profile's " <>
          "#{String.capitalize(profile["capability"] || "")} minimum"
  end

  defp location_problem(backend, profile) do
    if not location?(backend, profile["residency"]),
      do: "execution location is not declared local, and this profile requires local deployments"
  end

  defp target_auth?(backend), do: backend["auth"] != "client_passthrough"
  defp class_meets?(class, floor) when is_integer(class) and is_integer(floor), do: class >= floor
  defp class_meets?(_, _), do: false

  defp location?(backend, "local_only"),
    do: backend |> GatewayConfig.runtime_backend!() |> Backend.local?()

  defp location?(_, _), do: true

  defp subscription(%{"subscription_policy" => policy}), do: policy

  defp subscription(params) do
    case params["subscription_quota"] do
      value when value in [nil, ""] ->
        nil

      mode ->
        %{
          "quota" => mode,
          "adapter" => Map.get(params, "quota_adapter", "push"),
          "quota_path" => optional(params, "quota_path"),
          "foreground_reserve_percent" => number(params["quota_reserve"] || "20"),
          "paused" => params["subscription_paused"] in [true, "true"],
          "model_selection" => Map.get(params, "subscription_model_selection", "selected")
        }
    end
  end

  defp number(""), do: 20
  defp number(value) when is_number(value), do: value

  defp number(value) do
    case Float.parse(value) do
      {number, ""} -> number
      _ -> value
    end
  end

  defp declare_models(document, backend, params) do
    backend["models"]
    |> Enum.reject(&String.contains?(&1, "*"))
    |> Enum.reduce(document, fn model, current ->
      case optional(params, "class") do
        nil ->
          put_model_card(current, %{}, backend, model)

        class ->
          model_params = params |> Map.take(["capabilities"]) |> Map.put("class", class)
          put_model(current, model_params, backend["id"], model)
      end
    end)
  end

  defp auth(%{"auth" => "secret"} = params) do
    case text(params, "secret") do
      "" ->
        {:error, "Choose a named provider credential."}

      name ->
        with {:ok, type} <- ProviderAuth.scheme(params),
             do: {:ok, %{"type" => type, "secret" => name}}
    end
  end

  defp auth(%{"auth" => "env"} = params) do
    with {:ok, type} <- ProviderAuth.scheme(params) do
      case text(params, "credential_env") do
        "" ->
          {:error, "Enter the environment variable containing the provider credential."}

        name ->
          env_auth(type, name)
      end
    end
  end

  defp auth(%{"auth" => "provider"} = params) do
    if text(params, "provider") != "" and text(params, "dialect") == "",
      do: {:ok, "provider"},
      else:
        {:error,
         "Server-managed authentication requires a provider and the Provider-native API format."}
  end

  defp auth(%{"auth" => auth}) when auth in ~w(none client_passthrough), do: {:ok, auth}
  defp auth(_params), do: {:error, "Choose how the connection authenticates."}

  defp env_auth(type, name) do
    if CredentialEnv.reserved?(name),
      do: {:error, CredentialEnv.message(name, :reserved)},
      else: {:ok, %{"type" => type, "env" => name}}
  end

  defp optional(params, key) do
    case text(params, key) do
      "" -> nil
      value -> value
    end
  end

  defp updated_field(params, "max_parallel") do
    params |> optional("max_parallel") |> integer_field()
  end

  defp updated_field(params, field), do: optional(params, field)

  defp integer_field(nil), do: nil

  defp integer_field(value) do
    case Integer.parse(value) do
      {limit, ""} -> limit
      _ -> value
    end
  end

  defp merge_identity_fields(backend, params) do
    fields = Enum.filter(@identity_fields, &Map.has_key?(params, &1))

    Enum.reduce(fields, backend, fn field, current ->
      Map.put(current, field, updated_field(params, field))
    end)
  end

  defp structured_options(backend, params, existing) do
    backend
    |> put_telemetry(params, existing)
    |> put_hardware_model(params, existing)
  end

  defp put_telemetry(backend, %{"telemetry_enabled" => enabled} = params, existing) do
    telemetry =
      (existing["telemetry"] || %{})
      |> Map.put("enabled", enabled in [true, "true"])
      |> put_telemetry_fields(params, backend)

    Map.put(backend, "telemetry", telemetry)
  end

  defp put_telemetry(backend, _params, _existing), do: backend

  defp put_telemetry_fields(telemetry, params, backend) do
    telemetry =
      Enum.reduce(~w(interval_ms stale_ms timeout_ms), telemetry, fn field, current ->
        form_field = "telemetry_" <> field

        if Map.has_key?(params, form_field),
          do: put_profile_value(current, field, numeric_field(params, form_field, nil)),
          else: current
      end)

    telemetry =
      if Map.has_key?(params, "telemetry_adapter"),
        do:
          Map.put(
            telemetry,
            "adapter",
            optional(params, "telemetry_adapter") || backend["engine"]
          ),
        else: telemetry

    telemetry =
      if Map.has_key?(params, "telemetry_workload_scope"),
        do: Map.put(telemetry, "workload_scope", text(params, "telemetry_workload_scope")),
        else: telemetry

    if Map.has_key?(params, "telemetry_url"),
      do: telemetry_url(telemetry, optional(params, "telemetry_url")),
      else: telemetry
  end

  defp telemetry_url(telemetry, nil), do: Map.delete(telemetry, "url")
  defp telemetry_url(telemetry, url), do: Map.put(telemetry, "url", url)

  defp put_hardware_model(backend, %{"hardware_cost" => enabled} = params, existing) do
    model = hardware_model(enabled, params, existing["cost_model"] || %{})
    Map.put(backend, "cost_model", model)
  end

  defp put_hardware_model(backend, _params, _existing), do: backend

  defp hardware_model(enabled, params, existing) when enabled in [true, "true"] do
    Enum.reduce(@hardware_fields, existing, fn field, model ->
      if Map.has_key?(params, field),
        do: put_profile_value(model, field, numeric_field(params, field, nil)),
        else: model
    end)
  end

  defp hardware_model(_enabled, _params, _existing), do: nil

  defp numeric_field(params, field, default) do
    params |> optional(field) |> numeric_value(default)
  end

  defp numeric_value(nil, default), do: default

  defp numeric_value(value, _default) do
    case Float.parse(value) do
      {number, ""} -> normalize_number(number)
      _ -> value
    end
  end

  defp normalize_number(number) do
    if trunc(number) == number, do: trunc(number), else: number
  end

  defp text(params, key), do: params |> Map.get(key, "") |> stringify() |> String.trim()
  defp stringify(nil), do: ""
  defp stringify(value), do: to_string(value)
end
