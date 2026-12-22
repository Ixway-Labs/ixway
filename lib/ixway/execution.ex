defmodule Ixway.Execution do
  @moduledoc "Project-scoped application execution telemetry and annotations."

  import Ecto.Query

  alias Ixway.{Access, Changes}
  alias Ixway.Execution.{Credential, Project}
  alias Ixway.Gateway.{KeyCache, Keys}
  alias Ixway.Operator.Connections
  alias Ixway.Repo

  @telemetry_prefix "ixt_"

  @doc "Creates a project for a trusted internal caller and records its origin."
  @spec create_project(attrs :: map()) :: {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
  def create_project(attrs), do: Repo.transact(fn -> insert_project(attrs, nil, "internal") end)

  @doc "Checks operator authority and records the new project with its actor."
  @spec create_project(scope :: Ixway.Accounts.Scope.t(), attrs :: map()) ::
          {:ok, Project.t()} | {:error, :forbidden | Ecto.Changeset.t()}
  def create_project(scope, attrs) do
    scoped_transaction(scope, :operator_manage, nil, fn ->
      insert_project(attrs, Changes.actor_id(scope), "browser")
    end)
  end

  defp insert_project(attrs, actor_id, source) do
    with {:ok, project} <- %Project{} |> Project.changeset(attrs) |> Repo.insert() do
      log_project_created(project, actor_id, source)
      {:ok, project}
    end
  end

  @doc "Applies a trusted internal edit to the current project and publishes changes after commit."
  @spec update_project(project_id :: Ecto.UUID.t(), attrs :: map()) ::
          {:ok, Project.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def update_project(project_id, attrs) do
    Repo.transact(fn -> persist_project(project_id, attrs, :current, {nil, "internal"}) end)
    |> publish_project_result()
  end

  defp persist_project(project_id, attrs, expected_version, origin) do
    with {:ok, project_id} <- Ecto.UUID.cast(project_id),
         %Project{} = project <- Repo.get(Project, project_id),
         :ok <- expected_revision(project, expected_version) do
      result = project |> persisted_changeset(attrs) |> Repo.update()

      case result do
        {:ok, updated} ->
          log_project_update(project, updated, origin)
          {:ok, {updated, project != updated}}

        error ->
          error
      end
    else
      {:error, :stale_version} -> {:error, :stale_version}
      _missing_or_invalid -> {:error, :not_found}
    end
  end

  @doc "Reads the expected project revision from the edit before checking access and applying it."
  @spec update_project(
          scope :: Ixway.Accounts.Scope.t() | nil,
          project_id :: Ecto.UUID.t(),
          attrs :: map()
        ) :: {:ok, Project.t()} | {:error, atom() | Ecto.Changeset.t()}
  def update_project(scope, project_id, attrs) do
    expected =
      Map.get(
        attrs,
        :expected_version,
        Map.get(attrs, "expected_version", Map.get(attrs, :revision, Map.get(attrs, "revision")))
      )

    update_project(scope, project_id, attrs, expected)
  end

  @doc "Checks authority over the changed fields and applies the edit at the expected or current revision."
  @spec update_project(
          scope :: Ixway.Accounts.Scope.t() | nil,
          project_id :: Ecto.UUID.t(),
          attrs :: map(),
          expected_version :: integer() | String.t() | :current | nil
        ) :: {:ok, Project.t()} | {:error, atom() | Ecto.Changeset.t()}
  def update_project(scope, project_id, attrs, expected_version) do
    # Disabled projects remain recoverable by an assured deployment operator.
    action =
      if Access.allowed?(scope, :operator_manage), do: :operator_manage, else: :project_configure

    target = if action == :operator_manage, do: nil, else: project_id

    scoped_transaction(scope, action, target, fn ->
      with {:ok, target_id} <- Ecto.UUID.cast(project_id),
           %Project{} = project <- Repo.get(Project, target_id),
           :ok <- policy_authority(scope, project, attrs),
           do:
             persist_project(
               target_id,
               attrs,
               expected_version,
               {Changes.actor_id(scope), "browser"}
             ),
           else: (
             value when value in [nil, :error] -> {:error, :not_found}
             error -> error
           )
    end)
    |> publish_project_result()
  end

  @doc """
  Sets a project's envelope (ADR-0250 decision 1): the models its built
  profiles may target, pick or build, the request-rate ceiling each key is
  held to, and the most content it may keep. Only an organization admin
  (`operator_manage`) sets it, in either direction; a project admin sets
  nothing here, narrowing included, because the envelope is what they work
  inside. Fenced on the project's revision like `update_project/4`.

  Narrowing it rewrites nothing else: keys are clamped where they are
  projected (`Ixway.Gateway.Keys`) and built profiles are re-checked where
  they are projected (`Ixway.Execution.ProjectProfiles`), both on the
  `project_changed` this publishes.
  """
  @spec update_envelope(
          scope :: term(),
          project_id :: Ecto.UUID.t(),
          attrs :: map(),
          expected_version :: integer() | String.t() | :current | nil
        ) :: {:ok, Project.t()} | {:error, term()}
  def update_envelope(scope, project_id, attrs, expected_version) do
    attrs =
      Map.take(
        attrs,
        Project.envelope_fields() ++ Enum.map(Project.envelope_fields(), &to_string/1)
      )

    scoped_transaction(scope, :operator_manage, nil, fn ->
      with {:ok, id} <- Ecto.UUID.cast(project_id),
           %Project{} = project <- Repo.get(Project, id),
           :ok <- expected_revision(project, expected_version),
           {:ok, updated} <- project |> Project.envelope_changeset(attrs) |> Repo.update() do
        log_project_update(project, updated, {Changes.actor_id(scope), "browser"})
        {:ok, {updated, project != updated}}
      else
        value when value in [nil, :error] -> {:error, :not_found}
        error -> error
      end
    end)
    |> publish_project_result()
  end

  @doc """
  Sets the project level of routing policy (ADR-0250 decision 4): the
  routing profile a project's keys use when neither the key, its person nor
  their team names one. A project admin sets it inside the envelope. It must
  be a profile the project's keys may use — an organization profile on the
  project's allowed list, or one of the project's own built profiles — never
  another project's. Blank clears it.
  """
  @spec update_project_default(
          scope :: term(),
          project_id :: Ecto.UUID.t(),
          intent :: String.t() | nil,
          expected_version :: integer() | String.t() | :current | nil
        ) :: {:ok, Project.t()} | {:error, term()}
  def update_project_default(scope, project_id, intent, expected_version) do
    scoped_transaction(scope, :project_configure, project_id, fn ->
      with {:ok, id} <- Ecto.UUID.cast(project_id),
           %Project{} = project <- Repo.get(Project, id),
           :ok <- expected_revision(project, expected_version),
           changeset = Project.default_changeset(project, %{default_intent: intent}),
           :ok <- default_allowed(project, Ecto.Changeset.get_field(changeset, :default_intent)),
           {:ok, updated} <- Repo.update(changeset) do
        log_project_update(project, updated, {Changes.actor_id(scope), "browser"})
        {:ok, {updated, project != updated}}
      else
        value when value in [nil, :error] -> {:error, :not_found}
        error -> error
      end
    end)
    |> publish_project_result()
  end

  defp default_allowed(_project, nil), do: :ok

  defp default_allowed(project, name) do
    built = Repo.get_by(Ixway.Execution.ProjectProfile, name: name)

    cond do
      built && built.project_id != project.id ->
        {:error, "that profile belongs to another project"}

      built ->
        :ok

      not known_profile?(name, project) ->
        {:error, "no routing profile has that name"}

      is_list(project.credential_allowed_intents) and
          name not in project.credential_allowed_intents ->
        {:error, "the project's keys may not use that profile"}

      true ->
        :ok
    end
  end

  # A profile the stored topology holds is an organization profile, even
  # before the served registry reloads it: a control-MCP plan may put a
  # profile and name it as a default in one transaction.
  defp known_profile?(name, project) do
    Enum.any?(Connections.stored_document()["intents"] || [], &(&1["name"] == name)) or
      (Ixway.Gateway.Registry.intent(name) != :error and
         Ixway.Gateway.Registry.intent_owner(name) in [nil, project.id])
  end

  # The changeset `persist_project/4` writes: the full one only when the payload
  # names status or a credential policy key, otherwise the sampling one. The
  # authority check reads this same changeset, so a field the write ignores
  # (a stale `content_tier` on a sampling-only PATCH) is not an org-only change.
  defp persisted_changeset(project, attrs) do
    if Enum.any?(
         [
           :status,
           :credential_max_days,
           :credential_rpm_limit,
           :credential_tpm_limit,
           :credential_budget_usd,
           :credential_budget_window,
           :credential_allowed_intents
         ],
         &(Map.has_key?(attrs, &1) or Map.has_key?(attrs, to_string(&1)))
       ),
       do: Project.changeset(project, attrs),
       else: Project.sampling_changeset(project, attrs)
  end

  defp expected_revision(_project, :current), do: :ok

  defp expected_revision(project, version) when is_binary(version) do
    case Integer.parse(version) do
      {version, ""} -> expected_revision(project, version)
      _ -> {:error, :stale_version}
    end
  end

  defp expected_revision(%Project{revision: version}, version), do: :ok
  defp expected_revision(_, _), do: {:error, :stale_version}

  defp policy_authority(scope, project, attrs) do
    if Access.allowed?(scope, :operator_manage) or
         not (broader_policy?(project, attrs) or org_only_change?(project, attrs)),
       do: :ok,
       else: {:error, :forbidden}
  end

  # Status, content retention and ingest limits are organization-admin
  # settings, as on the browser's project tab. A caller holding only
  # `project_configure` is refused when the payload would change one of them;
  # resending the current value stays a no-op so a read-modify-write client
  # keeps working.
  defp org_only_change?(project, attrs) do
    changes = persisted_changeset(project, attrs).changes
    Enum.any?(Project.org_only_fields(), &Map.has_key?(changes, &1))
  end

  defp broader_policy?(project, attrs) do
    limits = [
      :credential_max_days,
      :credential_rpm_limit,
      :credential_tpm_limit,
      :credential_budget_usd
    ]

    Enum.any?(limits, &limit_expanded?(project, attrs, &1)) or
      intents_expanded?(project, attrs) or budget_window_changed?(project, attrs)
  end

  defp limit_expanded?(project, attrs, field) do
    case fetch(attrs, field) do
      {:ok, value} -> expanded_limit?(Map.get(project, field), value)
      :error -> false
    end
  end

  defp intents_expanded?(project, attrs) do
    case fetch(attrs, :credential_allowed_intents) do
      {:ok, value} -> expanded_intents?(project.credential_allowed_intents, value)
      :error -> false
    end
  end

  defp budget_window_changed?(project, attrs) do
    case fetch(attrs, :credential_budget_window) do
      {:ok, value} ->
        not is_nil(project.credential_budget_window) and value != project.credential_budget_window

      :error ->
        false
    end
  end

  defp fetch(attrs, field) do
    case Map.fetch(attrs, field) do
      :error -> Map.fetch(attrs, to_string(field))
      result -> result
    end
  end

  defp expanded_limit?(nil, _), do: false
  defp expanded_limit?(_old, value) when value in [nil, ""], do: true

  defp expanded_limit?(old, value) do
    Decimal.compare(Decimal.new(to_string(value)), Decimal.new(to_string(old))) == :gt
  rescue
    _ -> true
  end

  defp expanded_intents?(nil, _), do: false
  defp expanded_intents?(_old, nil), do: true

  defp expanded_intents?(old, value) when is_list(value),
    do: not MapSet.subset?(MapSet.new(value), MapSet.new(old))

  defp expanded_intents?(_, _), do: true

  # The change log (ADR-0281 decision 5): identity, status and defaults are
  # the project's own subject; the envelope fields are the envelope's.
  @project_created_fields [
    :slug,
    :name,
    :status,
    :content_tier,
    :profile_mode,
    :observe_only,
    :privacy_mode
  ]
  @project_logged_fields [
    :slug,
    :name,
    :status,
    :default_intent,
    :detail_sample_rate,
    :content_sample_rate,
    :tail_keep_errors,
    :tail_keep_slow_ms,
    :max_batch_bytes,
    :max_spans_per_batch,
    :max_attribute_bytes,
    :spans_per_second,
    :credential_max_days,
    :credential_tpm_limit,
    :credential_budget_usd,
    :credential_budget_window,
    :credential_allowed_intents
  ]

  defp log_project_created(project, actor_id, source) do
    Changes.record!(
      %{
        subject_type: "project",
        subject_id: project.id,
        project_id: project.id,
        action: "created",
        after: Changes.summary(project, @project_created_fields),
        source: source
      },
      actor_id
    )
  end

  defp log_project_update(old, new, {actor_id, source}) do
    for {subject_type, fields} <- [
          {"project", @project_logged_fields},
          {"project_envelope", Project.envelope_fields()}
        ],
        {before, after_} <- [Changes.diff(old, new, fields)] do
      Changes.record!(
        %{
          subject_type: subject_type,
          subject_id: new.id,
          project_id: new.id,
          action: "updated",
          before: before,
          after: after_,
          source: source
        },
        actor_id
      )
    end

    :ok
  end

  defp publish_project_result({:ok, {updated, true}}) do
    Ixway.Commands.after_commit(fn ->
      KeyCache.project_changed(updated.id)
      Phoenix.PubSub.broadcast(Ixway.PubSub, "ixway:projects", {:project_changed, updated.id})
    end)

    {:ok, updated}
  end

  defp publish_project_result({:ok, {updated, false}}), do: {:ok, updated}
  defp publish_project_result(error), do: error

  @doc "Issues a system telemetry credential and returns its plaintext token once."
  @spec create_credential(project_id :: Ecto.UUID.t(), attrs :: map()) ::
          {:ok, Credential.t(), plaintext :: String.t()} | {:error, Ecto.Changeset.t()}
  def create_credential(project_id, attrs) do
    {changeset, token} = prepare_credential(project_id, attrs)

    case Repo.insert(changeset) do
      {:ok, credential} -> {:ok, credential, token}
      {:error, changeset} -> {:error, changeset}
    end
  end

  @doc "Checks project authority and custody before issuing and auditing a telemetry credential."
  @spec create_credential(
          scope :: Ixway.Accounts.Scope.t(),
          project_id :: Ecto.UUID.t(),
          attrs :: map()
        ) :: {:ok, Credential.t(), String.t()} | {:error, term()}
  def create_credential(scope, project_id, attrs) do
    result =
      scoped_transaction(scope, :credential_issue, project_id, fn ->
        with {:ok, {changeset, token}} <- prepare_credential(scope, project_id, attrs),
             {:ok, credential} <- Repo.insert(changeset),
             do: {:ok, credential, token}
      end)

    audit_credential(scope, :telemetry_credential_issue, project_id, result)
    result
  end

  @doc false
  @spec prepare_credential(project_id :: Ecto.UUID.t(), attrs :: map()) ::
          {Ecto.Changeset.t(), plaintext :: String.t()}
  def prepare_credential(project_id, attrs) do
    token = @telemetry_prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    project_key = if Map.has_key?(attrs, "name"), do: "project_id", else: :project_id

    changeset =
      %Credential{}
      |> Credential.changeset(
        attrs
        |> Map.put(project_key, project_id)
        |> Map.put(
          if(project_key == "project_id", do: "custody_kind", else: :custody_kind),
          "system"
        )
      )
      |> Ecto.Changeset.put_change(:token_hash, Keys.hash_token(token))

    {changeset, token}
  end

  @doc "Applies custody and policy bounds to a credential changeset and generates the token without inserting it."
  @spec prepare_credential(
          scope :: Ixway.Accounts.Scope.t(),
          project_id :: Ecto.UUID.t(),
          attrs :: map()
        ) :: {:ok, {Ecto.Changeset.t(Credential.t()), String.t()}} | {:error, term()}
  def prepare_credential(scope, project_id, attrs) do
    with {:ok, authority} <- Keys.credential_attributes(scope, project_id, attrs) do
      attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

      attrs =
        Enum.reduce(authority, attrs, fn {key, value}, acc ->
          Map.put(acc, to_string(key), value)
        end)

      token =
        @telemetry_prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      changeset =
        %Credential{}
        |> Credential.changeset(Map.put(attrs, "project_id", project_id))
        |> Ecto.Changeset.put_change(:token_hash, Keys.hash_token(token))

      {:ok, {changeset, token}}
    end
  end

  @doc "Checks an execution token for the requested scope and returns its credential and active project."
  @spec authenticate(token :: String.t(), scope :: String.t()) ::
          {:ok, Credential.t(), Project.t()} | :error
  def authenticate(token, scope) when is_binary(token) and is_binary(scope) do
    query =
      from c in Credential,
        join: p in assoc(c, :project),
        where:
          c.token_hash == ^Keys.hash_token(token) and c.status == "active" and
            p.status == "active",
        select: {c, p}

    case Repo.one(query) do
      {%Credential{scopes: scopes} = credential, project} ->
        if scope in scopes and Keys.credential_entitled?(credential, project),
          do: {:ok, credential, project},
          else: :error

      _missing_or_forbidden ->
        :error
    end
  end

  def authenticate(_token, _scope), do: :error

  @doc "Lists the project’s telemetry credentials in creation order for internal callers."
  @spec list_credentials(project_id :: Ecto.UUID.t()) :: [Credential.t()]
  def list_credentials(project_id) do
    case Ecto.UUID.cast(project_id) do
      {:ok, id} ->
        Repo.all(
          from c in Credential,
            where: c.project_id == ^id,
            order_by: c.inserted_at
        )

      :error ->
        []
    end
  end

  @doc "Limits credential visibility to the caller’s current project permissions and ownership."
  @spec list_credentials(scope :: Ixway.Accounts.Scope.t() | nil, project_id :: Ecto.UUID.t()) ::
          [Credential.t()]
  def list_credentials(scope, project_id) do
    current = Access.current(scope)
    operator? = Access.allowed?(current, :project_configure, project_id)
    issuer? = project_id in Access.projects(current, :credential_issue)

    case current do
      %{user: %{id: id}} when issuer? ->
        list_credentials(project_id) |> Enum.filter(&(operator? or &1.owner_user_id == id))

      %{actor_type: actor} when actor in [:service, :system] and operator? ->
        list_credentials(project_id)

      _ ->
        []
    end
  end

  @doc "Revokes a telemetry credential only within its original project."
  @spec revoke_credential(project_id :: Ecto.UUID.t(), credential_id :: Ecto.UUID.t()) ::
          {:ok, Credential.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def revoke_credential(project_id, credential_id) do
    with {:ok, project_id} <- Ecto.UUID.cast(project_id),
         {:ok, credential_id} <- Ecto.UUID.cast(credential_id),
         %Credential{} = credential <-
           Repo.get_by(Credential, id: credential_id, project_id: project_id) do
      credential |> Credential.changeset(%{status: "revoked"}) |> Repo.update()
    else
      _missing_or_invalid -> {:error, :not_found}
    end
  end

  @doc "Rechecks project issuance and credential visibility before auditing the revocation attempt."
  @spec revoke_credential(
          scope :: Ixway.Accounts.Scope.t(),
          project_id :: Ecto.UUID.t(),
          credential_id :: Ecto.UUID.t()
        ) :: {:ok, Credential.t()} | {:error, atom() | Ecto.Changeset.t()}
  def revoke_credential(scope, project_id, credential_id) do
    result =
      scoped_transaction(scope, :credential_issue, project_id, fn ->
        case Enum.find(list_credentials(scope, project_id), &(&1.id == credential_id)) do
          nil -> {:error, :not_found}
          _credential -> revoke_credential(project_id, credential_id)
        end
      end)

    audit_credential(scope, :telemetry_credential_revoke, project_id, result)
    result
  end

  defp audit_credential(scope, action, project_id, result) do
    credential =
      case result do
        {:ok, %Credential{} = credential, _token} -> credential
        {:ok, %Credential{} = credential} -> credential
        _ -> nil
      end

    metadata = %{project_id: project_id, version: credential && credential.credential_version}

    audit = fn ->
      Access.audit(
        scope,
        action,
        credential && credential.id,
        if(credential, do: :allowed, else: :denied),
        metadata
      )
    end

    if credential,
      do: Ixway.Commands.after_commit(audit),
      else: Ixway.Commands.after_response(audit)
  end

  @doc "Lists all active projects in slug order for trusted callers."
  @spec list_projects() :: [Project.t()]
  def list_projects,
    do: Repo.all(from p in Project, where: p.status == "active", order_by: p.slug)

  @doc "Deployment inventory for trusted administration and global dashboard admission."
  @spec deployment_projects() :: [Project.t()]
  def deployment_projects, do: Repo.all(from p in Project, order_by: p.slug)

  @doc "Lists active projects the current caller may use for the requested action."
  @spec list_projects(scope :: Ixway.Accounts.Scope.t() | nil, action :: atom()) :: [Project.t()]
  def list_projects(scope, action \\ :aggregate_read) do
    projects = Access.projects(scope, action)

    Repo.all(
      from p in Project, where: p.id in ^projects and p.status == "active", order_by: p.slug
    )
  end

  @doc "Resolves a project ID or slug, using the default project for an omitted selector."
  @spec project_scope(String.t() | nil) :: Project.t()
  def project_scope(nil), do: Repo.get!(Project, Project.default_id())
  def project_scope(""), do: project_scope(nil)

  def project_scope(id_or_slug) when is_binary(id_or_slug) do
    project =
      case Ecto.UUID.cast(id_or_slug) do
        {:ok, id} -> Repo.get_by(Project, id: id, status: "active")
        :error -> Repo.get_by(Project, slug: id_or_slug, status: "active")
      end

    project || project_scope(nil)
  end

  defp scoped_transaction(scope, action, project_id, fun) do
    result =
      Repo.transaction(fn ->
        Access.lock!()

        case Access.authorize(scope, action, project_id) do
          :ok -> run_scoped(fun)
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, success} -> success
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_scoped(fun) do
    case fun.() do
      {:error, reason} -> Repo.rollback(reason)
      success -> success
    end
  end
end
