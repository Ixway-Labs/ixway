defmodule Ixway.Operator.Connections do
  @moduledoc """
  Structured connection and routing-profile writes over the existing topology.
  Credential and topology persistence commit together; publication occurs only
  after commit, secret first. Structured edits serialize and read the durable
  document so two operators adding connections cannot overwrite each other.
  """
  alias Ixway.Changes
  alias Ixway.Gateway.{Backend, Registry, Subscription}
  alias Ixway.Subscriptions.ModelWorker

  alias Ixway.Operator.{
    GatewayConfig,
    GatewayEditor,
    Secret,
    Secrets,
    Setting,
    Settings,
    SubscriptionPools
  }

  alias Ixway.Repo

  @typedoc """
  A check of the locked document before a write: `:ok`, or the refusal the
  write returns. Checked writers (`Ixway.Operator.GatewayChanges`) fence on
  their target's state with it.
  """
  @type check :: (document :: map() -> :ok | {:error, term()})

  @doc """
  Adds a connection from the connection form's fields, storing a new
  credential in the same transaction when the form carries one.

  `opts[:check]` (`t:check/0`) runs on the locked document first. Sources
  go through `Ixway.Changes.source/1`, so a plan's write is marked `"mcp"`.
  """
  @spec add_provider(map(), binary() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def add_provider(params, actor_id, opts \\ []) do
    check = Keyword.get(opts, :check, fn _document -> :ok end)

    result =
      Repo.transaction(fn ->
        document = locked_document()
        :ok = unwrap_check(check.(document))
        {params, credential} = credential(params)
        proposal = unwrap(GatewayEditor.save_backend(document, params))
        proposal = declare(proposal, params["declarations"])

        secret =
          if credential,
            do:
              unwrap(Secrets.persist_new(credential, actor_id, Changes.source("provider_setup")))

        ensure_reference!(params)

        setting =
          unwrap(
            Settings.persist(
              "gateway.topology",
              proposal,
              actor_id,
              Changes.source("provider_setup")
            )
          )

        %{setting: setting, secret: secret}
      end)

    case result do
      {:ok, %{setting: setting, secret: secret}} ->
        if secret, do: Secrets.publish(secret)
        Settings.publish(setting)
        enqueue_subscription_models(params["id"])
        {:ok, setting.value["value"]}

      error ->
        error
    end
  end

  defp enqueue_subscription_models(id) do
    case Registry.backend(id) do
      {:ok, %{subscription: %{"model_selection" => "all"}}} ->
        %{"backend" => id} |> ModelWorker.new() |> Oban.insert()

      _ ->
        :ok
    end
  end

  @doc "Publishes an opted-in model list against the connection identity captured before discovery."
  @spec refresh_subscription_models(
          backend :: map(),
          models :: [String.t()],
          expected_identity :: String.t()
        ) ::
          :ok | {:error, term()}
  def refresh_subscription_models(backend, models, expected_identity) do
    Repo.transaction(fn ->
      document = locked_document()
      saved = Enum.find(document["backends"], &(&1["id"] == backend.id))
      assert_subscription_current!(saved, expected_identity)
      persist_model_list(document, saved, models)
    end)
    |> publish_model_list()
  end

  defp assert_subscription_current!(nil, _expected), do: Repo.rollback(:stale_connection)

  defp assert_subscription_current!(saved, expected) do
    current = saved |> GatewayConfig.runtime_backend!() |> Backend.from_config!()

    unless get_in(saved, ["subscription", "model_selection"]) == "all" and
             Subscription.identity(current) == expected,
           do: Repo.rollback(:stale_connection)
  end

  defp persist_model_list(_document, %{"models" => models}, models), do: nil

  defp persist_model_list(document, saved, models) do
    updated = Map.put(saved, "models", models)
    backends = Enum.map(document["backends"], &if(&1["id"] == saved["id"], do: updated, else: &1))
    proposal = unwrap(GatewayConfig.validate(Map.put(document, "backends", backends)))
    unwrap(Settings.persist("gateway.topology", proposal, nil, "subscription_models"))
  end

  defp publish_model_list({:ok, nil}), do: :ok

  defp publish_model_list({:ok, setting}) do
    Settings.publish(setting)
    :ok
  end

  defp publish_model_list({:error, _} = error), do: error

  @doc """
  Checks a new connection's fields exactly as `add_provider/2` would, without
  writing anything, and returns the backend object it would store. A new
  credential is checked but not kept; the returned object names no secret.
  """
  @spec check_provider(map()) :: {:ok, map()} | {:error, term()}
  def check_provider(params) do
    # A new credential's name was checked as unused; it is not stored yet.
    with {:ok, checked, credential} <- new_credential(params),
         :ok <- if(credential, do: :ok, else: reference(checked)),
         {:ok, proposal} <- GatewayEditor.save_backend(stored_document(), checked) do
      {:ok, Enum.find(proposal["backends"], &(&1["id"] == checked["id"]))}
    end
  end

  @doc """
  Writes a page's staged model changes (`GatewayEditor.save_model_specs/2`)
  as one topology revision.
  """
  @spec save_model_specs([map()], binary() | nil) :: {:ok, map()} | {:error, term()}
  def save_model_specs(changes, actor_id),
    do: edit_topology(changes, actor_id, &GatewayEditor.save_model_specs/2, "model_specs")

  @doc """
  `save_model_specs/2` after `check` (`t:check/0`) passes on the locked
  document, so a fence and the write it guards read the same state.
  """
  @spec save_model_specs([map()], binary() | nil, check()) :: {:ok, map()} | {:error, term()}
  def save_model_specs(changes, actor_id, check) when is_function(check, 1) do
    edit_topology(
      changes,
      actor_id,
      fn document, changes ->
        with :ok <- check.(document), do: GatewayEditor.save_model_specs(document, changes)
      end,
      "model_specs"
    )
  end

  @doc "The topology document as stored, or as configured before anything was saved."
  @spec stored_document() :: map()
  def stored_document do
    case Repo.get(Setting, "gateway.topology") do
      %{value: %{"value" => document}} when document != %{} -> document
      _ -> GatewayConfig.editable()
    end
  end

  @doc "Deletes an unreferenced connection while retaining separately managed credentials."
  @spec delete_provider(String.t(), binary() | nil) :: {:ok, map()} | {:error, term()}
  def delete_provider(id, actor_id),
    do: edit_topology(id, actor_id, &GatewayEditor.delete_backend/2, "provider_setup")

  @doc "Audits and publishes an admission state change while preserving backend identity."
  @spec change_backend_lifecycle(String.t(), String.t(), binary() | nil) ::
          {:ok, map()} | {:error, term()}
  def change_backend_lifecycle(id, lifecycle, actor_id),
    do:
      edit_topology(
        {id, lifecycle},
        actor_id,
        &GatewayEditor.backend_lifecycle/2,
        "backend_lifecycle"
      )

  @doc """
  `change_backend_lifecycle/3` after `check` (`t:check/0`) passes on the
  locked document (`Ixway.Operator.GatewayChanges.change_lifecycle/4`).
  """
  @spec change_backend_lifecycle(String.t(), String.t(), binary() | nil, check()) ::
          {:ok, map()} | {:error, term()}
  def change_backend_lifecycle(id, lifecycle, actor_id, check) when is_function(check, 1),
    do:
      edit_topology(
        {id, lifecycle},
        actor_id,
        fn document, change ->
          with :ok <- check.(document), do: GatewayEditor.backend_lifecycle(document, change)
        end,
        "backend_lifecycle"
      )

  @doc """
  Installs or replaces one complete backend object in the topology.

  Unlike `add_provider/2` this takes the backend as it should be stored rather
  than a connection form's fields, which is what a backend the system derives
  rather than an operator types — a managed Codex account's — needs. Replacing
  by id keeps it idempotent, so attaching twice is not an error.
  """
  @spec attach_backend(map(), binary() | nil) :: {:ok, map()} | {:error, term()}
  def attach_backend(%{"id" => id} = backend, actor_id) when is_binary(id) do
    edit_topology(backend, actor_id, fn document, backend ->
      backends =
        document
        |> Map.get("backends", [])
        |> Enum.reject(&(&1["id"] == id))
        |> Kernel.++([backend])

      {:ok, Map.put(document, "backends", backends)}
    end)
  end

  @doc "Writes one whole routing profile (`GatewayEditor.put_profile/2`) under the topology lock."
  @spec put_profile(map(), binary() | nil) :: {:ok, map()} | {:error, term()}
  def put_profile(change, actor_id),
    do: edit_topology(change, actor_id, &GatewayEditor.put_profile/2, "routing_profile_editor")

  @doc """
  `put_profile/2` after `check` (`t:check/0`) passes on the locked document,
  so a checked writer's validation and the write it guards read the same
  state (`Ixway.Operator.RoutingChanges`).
  """
  @spec put_profile(map(), binary() | nil, check()) :: {:ok, map()} | {:error, term()}
  def put_profile(change, actor_id, check) when is_function(check, 1) do
    edit_topology(
      change,
      actor_id,
      fn document, change ->
        with :ok <- check.(document), do: GatewayEditor.put_profile(document, change)
      end,
      "routing_profile_editor"
    )
  end

  @doc "Deletes a reviewed routing profile under the topology lock after the checked writer's check."
  @spec delete_profile(map(), binary() | nil, check()) :: {:ok, map()} | {:error, term()}
  def delete_profile(change, actor_id, check) when is_function(check, 1) do
    edit_topology(
      change,
      actor_id,
      fn document, change ->
        with :ok <- check.(document), do: GatewayEditor.delete_profile(document, change)
      end,
      "routing_profile_editor"
    )
  end

  # Persist inside the account transaction without attaching missing backends
  # or replacing deployment settings. The caller publishes the returned setting
  # only after the account and topology commit.
  @doc false
  @spec persist_codex_models(String.t(), [String.t()], String.t() | nil) ::
          {:ok, Setting.t() | nil} | {:error, term()}
  def persist_codex_models(account_id, models, actor_id) do
    document = locked_document()
    id = "codex-" <> account_id
    backends = Map.get(document, "backends", [])

    updated =
      Enum.map(backends, fn backend ->
        if backend["id"] == id and backend["codex_account_id"] == account_id,
          do: Map.put(backend, "models", models),
          else: backend
      end)

    if updated == backends do
      {:ok, nil}
    else
      Settings.persist(
        "gateway.topology",
        Map.put(document, "backends", updated),
        actor_id,
        Changes.source("codex_policy")
      )
    end
  end

  @doc "Applies a single reviewed model edit to the current topology."
  @spec save_model(map(), binary() | nil) :: {:ok, map()} | {:error, term()}
  def save_model(params, actor_id),
    do: edit_topology(params, actor_id, &GatewayEditor.save_model/2)

  @doc "Imports a catalog description only if the locked model inventory still has no card."
  @spec import_model_card(map(), binary() | nil) :: {:ok, map()} | {:error, term()}
  def import_model_card(params, actor_id),
    do: edit_topology(params, actor_id, &GatewayEditor.import_model_card/2, "model_card_import")

  @doc "Publishes calibrated model-deployment facts independently of quality declarations."
  @spec save_model_profile(map(), binary() | nil) :: {:ok, map()} | {:error, term()}
  def save_model_profile(params, actor_id),
    do:
      edit_topology(params, actor_id, &GatewayEditor.save_model_profile/2, "model_profile_setup")

  @doc "Publishes a reviewed calibration only after checking the locked deployment identity."
  @spec save_calibration(map(), binary() | nil, String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def save_calibration(measurement, actor_id, expected_review \\ nil),
    do:
      edit_topology(
        measurement,
        actor_id,
        &GatewayEditor.save_calibration(&1, &2, expected_review),
        "fleet_calibration"
      )

  @doc "Publishes operator-reviewed quality classes from the optional public clustering contract."
  @spec save_performance_manifest(map(), binary() | nil, String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def save_performance_manifest(manifest, actor_id, expected_review \\ nil),
    do:
      edit_topology(
        manifest,
        actor_id,
        &GatewayEditor.save_performance_manifest(&1, &2, expected_review),
        "model_performance_review"
      )

  @doc "Applies the supplied model edits together in one topology write."
  @spec save_models([map()], binary() | nil) :: {:ok, map()} | {:error, term()}
  def save_models(models, actor_id),
    do: edit_topology(models, actor_id, &GatewayEditor.save_models/2)

  @doc "Writes connection ownership under the topology lock at its reviewed revision."
  @spec put_subscription_owner(String.t(), map() | nil, String.t(), binary() | nil) ::
          {:ok, map()} | {:error, term()}
  def put_subscription_owner(id, policy, expected, actor_id),
    do:
      edit_topology(
        {id, policy, expected},
        actor_id,
        &SubscriptionPools.edit_owner/2
      )

  defp edit_topology(params, actor_id, editor, source \\ "profile_setup") do
    result =
      Repo.transaction(fn ->
        document = locked_document()
        proposal = unwrap(editor.(document, params))
        unwrap(Settings.persist("gateway.topology", proposal, actor_id, Changes.source(source)))
      end)

    case result do
      {:ok, setting} ->
        Settings.publish(setting)
        {:ok, setting.value["value"]}

      error ->
        error
    end
  end

  defp locked_document do
    Repo.query!("SELECT pg_advisory_xact_lock(81473, 1)")
    stored_document()
  end

  # A connection's per-model quality classes, chosen in the same step as the
  # connection itself (the Add-provider wizard's model list).
  defp declare(proposal, [_ | _] = declarations),
    do: unwrap(GatewayEditor.save_models(proposal, declarations))

  defp declare(proposal, _none), do: proposal

  defp credential(params) do
    case new_credential(params) do
      {:ok, params, credential} -> {params, credential}
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp new_credential(%{"auth" => "new_secret"} = params) do
    name = credential_name(params)
    value = String.trim(params["credential"] || "")

    cond do
      Repo.get(Secret, name) ->
        {:error,
         {:invalid_field, :credential_name,
          "That credential name already exists. Choose Use a saved credential or a new name."}}

      problem = credential_problem(value) ->
        {:error, {:invalid_field, :credential, problem}}

      true ->
        {:ok, Map.merge(params, %{"auth" => "secret", "secret" => name}),
         %{name: name, purpose: "provider", credential: value}}
    end
  end

  defp new_credential(params), do: {:ok, params, nil}

  defp credential_name(params) do
    name =
      case String.trim(params["credential_name"] || "") do
        "" ->
          prefix = params["id"] || "backend"

          prefix =
            prefix
            |> String.downcase()
            |> String.replace(~r/[^a-z0-9_.-]/, "-")
            |> String.slice(0, 18)

          "provider." <> prefix <> "." <> Ecto.UUID.generate()

        value ->
          value
      end

    name
  end

  defp credential_problem(""),
    do:
      "Enter a provider key or token, or choose No authentication for a server that does not require one."

  defp credential_problem(value) do
    if String.starts_with?(String.downcase(value), "bearer ") or
         String.contains?(value, ["\r", "\n"]),
       do: "Paste only the raw key or token, without a Bearer prefix or line breaks."
  end

  defp ensure_reference!(params) do
    case reference(params) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # A named credential must already be a provider credential.
  defp reference(%{"auth" => "secret", "secret" => name}) do
    case Repo.get(Secret, name) do
      %{purpose: "provider"} -> :ok
      _ -> {:error, "Choose an existing provider credential."}
    end
  end

  defp reference(_), do: :ok

  defp unwrap_check(:ok), do: :ok
  defp unwrap_check({:error, reason}), do: Repo.rollback(reason)

  defp unwrap({:ok, value}), do: value
  defp unwrap({:error, reason}), do: Repo.rollback(reason)
end
