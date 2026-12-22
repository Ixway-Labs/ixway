defmodule Ixway.Execution.ProjectProfiles do
  @moduledoc """
  Routing profiles a project builds inside its envelope (ADR-0250 decisions
  1 and 3), and their projection into the gateway registry.

  ## Where they live

  In their own table, `project_routing_profiles`, projected into
  `Ixway.Gateway.Registry` beside the topology's intents — not in the
  topology document under a project namespace. Three reasons:

    * **Authority.** A project admin holds `project_configure` for their own
      projects and nothing that writes the topology. A row per profile is
      checked against that one project in the transaction that writes it;
      a project namespace inside the topology would need the topology's
      write path to admit a project role for part of one document.
    * **The envelope is in Postgres.** Whether a profile may route, and to
      which of its targets, depends on the project's envelope as it is now.
      The projection reads both together, so narrowing the envelope re-checks
      every profile without rewriting any of them, and the profile is still
      there, marked invalid, for its admin to fix.
    * **Isolation.** The registry records which project built each profile
      (`Ixway.Gateway.Registry.intent_owner/1`), so only that project's keys can reach it
      (`Ixway.Gateway.Registry.intent_for/2`, `Ixway.Gateway.ProfileAccess`).

  The registry keeps the projected set across topology reloads, and a
  topology intent or alias of the same name always wins.

  ## Validity

  `validate/2` is the save-time check; `status/2` is the same check applied
  to a stored profile against today's envelope. A profile that has become
  invalid is projected with only the targets the envelope still allows, so
  it stops routing to a model the moment the envelope drops it; with none
  left, or with build withdrawn, or on a disabled project, it is not
  projected at all and a key naming it passes its name through as a model.

  Nothing here is on the request path: `warm/0` runs in
  `Ixway.Org.RoutingPolicy.Projector`'s task.
  """

  import Ecto.Query

  require Logger

  alias Ixway.{Access, Changes, Repo}
  alias Ixway.Execution.{Project, ProjectProfile}
  alias Ixway.Gateway.{Backend, Intent, Registry}
  alias Ixway.Operator.GatewayConfig

  @suffix ~r/\A[a-z0-9][a-z0-9._-]{0,62}\z/
  @classes ~w(light standard frontier)
  @built_fields ~w(name capability targets fallbacks)

  @type status :: %{
          state: :valid | :invalid,
          reasons: [String.t()],
          routes_to: [String.t()]
        }

  @doc "A project's built profiles, by name."
  @spec list(project_id :: Ecto.UUID.t()) :: [ProjectProfile.t()]
  def list(project_id) do
    Repo.all(from p in ProjectProfile, where: p.project_id == ^project_id, order_by: p.name)
  end

  @doc "The quality classes a built profile may declare."
  @spec classes() :: [String.t()]
  def classes, do: @classes

  @doc "A model's envelope name: `backend/model`, the way a target names it."
  @spec model_key(backend :: String.t(), model :: String.t()) :: String.t()
  def model_key(backend, model), do: backend <> "/" <> model

  @doc """
  The stored document for a project's profile, including optional conditional
  fallbacks picked from its models. The ordinary validation checks membership
  and the project's current envelope before saving.
  """
  @spec document(Project.t(), suffix :: String.t(), class :: String.t(), models :: [String.t()]) ::
          map()
  @spec document(Project.t(), String.t(), String.t(), [String.t()], map()) :: map()
  def document(%Project{slug: slug}, suffix, class, models, fallbacks \\ %{}) do
    document = %{
      "name" => slug <> "/" <> String.trim(to_string(suffix)),
      "capability" => class,
      "targets" => Enum.map(models, &model_target/1)
    }

    selected =
      for {trigger, model} <- fallbacks,
          trigger in ~w(safety capacity),
          is_binary(model) and model != "",
          into: %{},
          do: {trigger, model_target(model)}

    if selected == %{}, do: document, else: Map.put(document, "fallbacks", selected)
  end

  defp model_target(model) do
    case String.split(model, "/", parts: 2) do
      [backend, id] -> %{"backend" => backend, "model" => id}
      _other -> %{"backend" => model, "model" => ""}
    end
  end

  @doc """
  The save-time check: the project may build, the name is the project's and
  free, the document names no routing strategy and only the fields a built
  profile has, the document is a valid profile, and every target is a model
  a provider serves and the envelope allows. A sentence names the first
  problem.

  A built profile is a class, models in order and fallbacks (ADR-0250). A
  strategy is an organization admin's: several call an install judge on the
  install's credential (System One, Task intent, the classifier), and Task
  intent's blocking discovery does so while the client waits. Refusing it
  here, not only in the editor, keeps those paid calls an organization
  admin's choice whoever calls this context.
  """
  @spec validate(Project.t(), document :: map()) :: :ok | {:error, String.t()}
  def validate(%Project{} = project, %{} = document) do
    with :ok <- may_build(project),
         :ok <- name_ok(project, document["name"]),
         :ok <- no_strategy(document),
         :ok <- built_fields(document),
         {:ok, intent} <- decode(project, document),
         :ok <- targets_served(intent.targets),
         do: targets_allowed(project, intent.targets)
  end

  def validate(_project, _document), do: {:error, "the profile could not be read"}

  @doc "A stored profile checked against the envelope as it is now."
  @spec status(Project.t(), ProjectProfile.t()) :: status()
  def status(%Project{} = project, %ProjectProfile{document: document}) do
    targets = targets_of(document)
    allowed = Enum.filter(targets, &allowed?(project, &1))
    served = Enum.filter(allowed, &served?/1)

    reasons =
      [
        project.status != "active" && "The project is disabled.",
        project.profile_mode != "build" &&
          "This project's admins may no longer build profiles.",
        allowed != targets &&
          "Uses models the envelope no longer allows: " <>
            Enum.map_join(targets -- allowed, ", ", &key/1) <> ".",
        served != allowed &&
          "Targets models no provider serves: " <>
            Enum.map_join(allowed -- served, ", ", &key/1) <> "."
      ]
      |> Enum.filter(&is_binary/1)

    routes_to =
      if project.status == "active" and project.profile_mode == "build",
        do: Enum.map(served, &key/1),
        else: []

    %{
      state: if(reasons == [], do: :valid, else: :invalid),
      reasons: reasons,
      routes_to: routes_to
    }
  end

  @doc """
  Creates or replaces one of a project's built profiles, checked against the
  envelope in the transaction that writes it. A name another project holds is
  refused, never taken over.
  """
  @spec put(scope :: term(), project_id :: Ecto.UUID.t(), document :: map()) ::
          {:ok, ProjectProfile.t()} | {:error, term()}
  def put(scope, project_id, %{} = document) do
    project_transaction(scope, project_id, fn project ->
      previous = Repo.get_by(ProjectProfile, name: document["name"], project_id: project.id)

      with :ok <- validate(project, document),
           {:ok, row} <- write(project, document) do
        log_profile(scope, row, profile_action(previous), previous, row)
        {:ok, row}
      end
    end)
  end

  defp profile_action(nil), do: "created"
  defp profile_action(_previous), do: "updated"

  defp delete_logged(scope, row) do
    with {:ok, deleted} <- Repo.delete(row) do
      log_profile(scope, row, "deleted", row, nil)
      {:ok, deleted}
    end
  end

  # The change log (ADR-0281 decision 5). A profile document is routing
  # configuration — class, targets, fallbacks — and holds no secret.
  defp log_profile(scope, row, action, before, after_) do
    Changes.record!(
      %{
        subject_type: "project_profile",
        subject_id: row.project_id <> ":" <> row.name,
        project_id: row.project_id,
        action: action,
        before: before && Changes.summary(before, [:revision, :document]),
        after: after_ && Changes.summary(after_, [:revision, :document]),
        source: "browser"
      },
      Changes.actor_id(scope)
    )
  end

  defp write(project, document) do
    case Repo.get_by(ProjectProfile, name: document["name"]) do
      nil ->
        %ProjectProfile{project_id: project.id}
        |> ProjectProfile.changeset(%{name: document["name"], document: document})
        |> Repo.insert()

      %ProjectProfile{project_id: owner} = row when owner == project.id ->
        row
        |> ProjectProfile.changeset(%{document: document})
        |> Ecto.Changeset.put_change(:revision, row.revision + 1)
        |> Repo.update()

      %ProjectProfile{} ->
        {:error, "another project already has a profile of that name"}
    end
  end

  @doc "Removes one of a project's built profiles."
  @spec delete(scope :: term(), project_id :: Ecto.UUID.t(), name :: String.t()) ::
          {:ok, ProjectProfile.t()} | {:error, term()}
  def delete(scope, project_id, name) do
    project_transaction(scope, project_id, fn project ->
      case Repo.get_by(ProjectProfile, name: name, project_id: project.id) do
        nil ->
          {:error, :not_found}

        row ->
          delete_logged(scope, row)
      end
    end)
  end

  # Published after the transaction, through `Ixway.Commands.after_commit/1`:
  # inside a checked command it waits for that command's commit; alone it
  # runs now, the transaction having committed.
  defp project_transaction(scope, project_id, fun) do
    result =
      Repo.transaction(fn ->
        Access.lock!()

        with {:ok, id} <- Ecto.UUID.cast(project_id),
             :ok <- Access.authorize(scope, :project_configure, id),
             %Project{} = project <-
               Repo.one(from p in Project, where: p.id == ^id, lock: "FOR UPDATE"),
             {:ok, result} <- fun.(project) do
          result
        else
          nil -> Repo.rollback(:not_found)
          :error -> Repo.rollback(:not_found)
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    with {:ok, %ProjectProfile{project_id: id}} <- result do
      Ixway.Commands.after_commit(fn -> changed(id) end)
      result
    end
  end

  @doc "Tells every node a project's profiles or envelope changed."
  @spec changed(project_id :: Ecto.UUID.t()) :: :ok
  def changed(project_id) do
    Phoenix.PubSub.broadcast(Ixway.PubSub, "ixway:projects", {:project_changed, project_id})
  end

  @doc """
  Projects every routable built profile into this node's registry. Never
  raises: a failure logs and leaves the registry's set as it was.
  """
  @spec warm() :: :ok | {:error, :no_owner | Exception.t()}
  def warm do
    case Process.whereis(Registry) do
      nil ->
        {:error, :no_owner}

      _owner ->
        project() |> Registry.put_project_intents()
    end
  rescue
    exception ->
      Logger.warning("project profile warm failed: #{Exception.message(exception)}")
      {:error, exception}
  end

  @doc "Every routable built profile, read from Postgres, as the registry takes them."
  @spec project() :: %{optional(String.t()) => %{intent: Intent.t(), project_id: Ecto.UUID.t()}}
  def project do
    rows =
      Repo.all(
        from r in ProjectProfile,
          join: p in Project,
          on: p.id == r.project_id,
          order_by: r.name,
          select: {p, r}
      )

    entries(rows)
  end

  @doc "The projection, pure over loaded rows."
  @spec entries([{Project.t(), ProjectProfile.t()}]) :: map()
  def entries(rows) do
    for {project, row} <- rows,
        %{routes_to: [_ | _] = routes_to} <- [status(project, row)],
        {:ok, intent} <- [routable(project, row.document, routes_to)],
        into: %{},
        do: {intent.name, %{intent: intent, project_id: project.id}}
  end

  defp routable(project, document, routes_to) do
    targets = Enum.filter(document["targets"] || [], &(key(&1) in routes_to))

    fallbacks =
      Map.reject(document["fallbacks"] || %{}, fn {_trigger, target} -> target not in targets end)

    decode(project, document |> Map.put("targets", targets) |> Map.put("fallbacks", fallbacks))
  end

  defp may_build(%Project{slug: "ixway"}),
    do: {:error, "a project named ixway cannot build profiles; ixway/ is the organization's"}

  defp may_build(%Project{status: status}) when status != "active",
    do: {:error, "the project is disabled"}

  defp may_build(%Project{profile_mode: "build"}), do: :ok

  defp may_build(_project),
    do: {:error, "this project's admins may only pick organization profiles"}

  defp name_ok(%Project{slug: slug} = project, name) when is_binary(name) do
    prefix = slug <> "/"

    cond do
      not String.starts_with?(name, prefix) ->
        {:error, "the name must start with #{prefix}"}

      not Regex.match?(@suffix, String.replace_prefix(name, prefix, "")) ->
        {:error, "after #{prefix}, use lower-case letters, digits, dots, dashes or underscores"}

      Registry.model_alias(name) != :error or
          (Registry.intent(name) != :error and Registry.intent_owner(name) != project.id) ->
        {:error, "an organization profile or alias already has that name"}

      Registry.backends_serving(name) != [] ->
        {:error, "a provider serves a model of that name"}

      true ->
        :ok
    end
  end

  defp name_ok(_project, _name), do: {:error, "the profile needs a name"}

  defp no_strategy(%{"strategy" => strategy}) when not is_nil(strategy),
    do:
      {:error,
       "a built profile has no routing strategy; an organization admin sets strategies " <>
         "on organization profiles"}

  defp no_strategy(_document), do: :ok

  # The editor writes exactly these (`document/5`). Anything else a profile
  # may state — a requested tier, a mode, a pin, price or placement limits —
  # is an organization admin's: `requested_tier: "hint"` would waive the
  # floor the client's named class sets (ADR-0083) for the project's keys.
  defp built_fields(document) do
    case document |> Map.keys() |> Enum.reject(&(&1 in @built_fields)) |> Enum.sort() do
      [] ->
        :ok

      extra ->
        {:error,
         "a built profile has only a name, a quality class, models and fallback models, " <>
           "not " <> Enum.join(extra, ", ")}
    end
  end

  defp decode(%Project{slug: slug}, document) do
    {:ok, document |> GatewayConfig.runtime_intent!() |> Intent.from_config!(namespace: slug)}
  rescue
    exception in [ArgumentError, KeyError] -> {:error, Exception.message(exception)}
  end

  defp targets_served(targets) do
    case Enum.reject(targets, &served?/1) do
      [] -> :ok
      missing -> {:error, "no provider serves " <> Enum.map_join(missing, ", ", &key/1)}
    end
  end

  defp targets_allowed(project, targets) do
    case Enum.reject(targets, &allowed?(project, &1)) do
      [] -> :ok
      outside -> {:error, "the envelope does not allow " <> Enum.map_join(outside, ", ", &key/1)}
    end
  end

  defp allowed?(%Project{allowed_models: nil}, _target), do: true
  defp allowed?(%Project{allowed_models: models}, target), do: key(target) in models

  defp served?(target) do
    case target do
      %{backend: backend, model: model} -> served?(backend, model)
      %{"backend" => backend, "model" => model} -> served?(backend, model)
      _other -> false
    end
  end

  defp served?(backend, model) when is_binary(backend) and is_binary(model),
    do: Enum.any?(Registry.backends_serving(model), &(Backend.id(&1) == backend))

  defp served?(_backend, _model), do: false

  defp targets_of(document) do
    document |> Map.get("targets", []) |> List.wrap() |> Enum.filter(&is_map/1)
  end

  defp key(%{backend: backend, model: model}), do: model_key(backend, model)

  defp key(%{"backend" => backend, "model" => model})
       when is_binary(backend) and is_binary(model),
       do: model_key(backend, model)

  defp key(other), do: inspect(other)
end
