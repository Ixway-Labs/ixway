defmodule Ixway.Admin.Operations.KeyCreate do
  @moduledoc """
  Create an inference key with a finite expiry and a budget.

  Tier 2. See `Ixway.Admin.Operation`.

  ADR-0281 decision 5 sets the limits a plan cannot drop: the key expires (in
  at most 90 days and within the project's credential lifetime), and it has a
  budget. Raw capture follows New key capture (`Ixway.Gateway.NewKeyCapture`)
  as on every other path that mints a key: a plan that does not say gets the
  instance default (on unless the setting is off), and one that asks for the
  opposite of a locked setting is refused. The approval page states which,
  and the fence pins it. The key is issued through
  `Ixway.Admin.create_key/2`, the checked writer the key pages call, which
  re-checks `credential_issue` with assurance and attaches the key's
  organization principal. The approving person owns the key.

  The plaintext `ixk_` value is returned only as the apply result's `reveal`,
  which the approval page shows once. It is in no summary or description.

  The fence pins the name as free and the project's credential policy (its
  status, lifetime, budget and rate ceilings and model list) as read at
  planning, so a project edit in between refuses the key rather than issuing
  it under rules the person did not see.

  A project named by slug that a `project.create` earlier in the same plan
  creates is described as that new project, with its default credential
  policy (`describe/3`, `Ixway.Admin.Operations.PlannedProject`); the fence
  then also carries `"created_in_plan"`, and apply issues the key only in
  the project this plan created.
  """
  @behaviour Ixway.Admin.Operation

  import Ecto.Query

  alias Ixway.{Access, Admin, Repo}
  alias Ixway.Admin.Operations.PlannedProject
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Key, NewKeyCapture}

  @max_days 90
  @windows ~w(daily weekly monthly)
  @fields ~w(name project_id project budget_usd budget_window expires_in_days raw_capture)

  @impl true
  def kind, do: "key.create"

  @impl true
  def tier, do: 2

  @impl true
  def summary,
    do:
      "Create an inference key in a project with a required budget and expiry; raw capture " <>
        "follows the instance's New key capture setting unless raw_capture chooses. The key is " <>
        "shown once on the approval page, never to the harness."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["name", "budget_usd", "expires_in_days"],
      "properties" => %{
        "name" => %{"type" => "string", "maxLength" => 160, "description" => "Unique key name."},
        "project_id" => %{"type" => "string", "description" => "Project ID."},
        "project" => %{"type" => "string", "description" => "Project slug, instead of its ID."},
        "budget_usd" => %{
          "type" => "number",
          "exclusiveMinimum" => 0,
          "description" => "Spend budget in US dollars per window."
        },
        "budget_window" => %{
          "type" => "string",
          "enum" => @windows,
          "description" => "Budget window. Defaults to the project's, or monthly."
        },
        "expires_in_days" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => @max_days,
          "description" => "Days until the key expires; within the project's credential lifetime."
        },
        "raw_capture" => raw_capture_schema()
      }
    }
  end

  @doc """
  The `raw_capture` input every plan-issued credential accepts. Shared with
  `Ixway.Admin.Operations.HarnessBundleCreate`.
  """
  @spec raw_capture_schema() :: map()
  def raw_capture_schema do
    %{
      "type" => "boolean",
      "description" =>
        "Store raw request and response bodies sent with the key. Omit it for the instance's " <>
          "New key capture default (normally on). False disables body capture only. " <>
          "Labeling can still run unless the key or project uses privacy mode. An instance that " <>
          "locks new keys on or off refuses the opposite."
    }
  end

  @doc """
  Whether a plan-issued credential captures, under New key capture now
  (`Ixway.Gateway.NewKeyCapture.resolve/1`): the plan's own `true` or
  `false`, or the instance default for `nil` (not given). Params cast before
  capture was an input carry no `raw_capture` at all: their approval page said
  capture was off, so they ask for off.
  """
  @spec capture(params :: map()) :: {:ok, boolean()} | {:error, String.t()}
  def capture(params), do: params |> requested_capture() |> NewKeyCapture.resolve()

  defp requested_capture(%{"raw_capture" => requested}) when is_boolean(requested), do: requested
  defp requested_capture(%{"raw_capture" => nil}), do: nil
  defp requested_capture(_cast_before_capture), do: false

  @doc """
  At apply, the capture the approval page showed (`"raw_capture"` in the
  fence) if New key capture still gives it; `:stale_revision` when the
  setting changed what the plan would get, or the refusal.
  """
  @spec capture_fenced(params :: map(), fence :: map()) ::
          {:ok, boolean()} | {:error, :stale_revision | String.t()}
  def capture_fenced(params, fence) do
    with {:ok, capture} <- capture(params) do
      case fence do
        %{"raw_capture" => ^capture} -> {:ok, capture}
        %{"raw_capture" => _described} -> {:error, :stale_revision}
        _fenced_before_capture -> {:ok, capture}
      end
    end
  end

  @impl true
  def cast(args) when is_map(args) do
    with :ok <- known_fields(args),
         {:ok, name} <- name(args["name"]),
         {:ok, limits} <- cast_limits(args) do
      {:ok, Map.put(limits, "name", name)}
    end
  end

  def cast(_args), do: {:error, "Pass the key's fields as an object."}

  @doc """
  The project reference and the limits every plan-issued credential carries:
  `budget_usd` (required, above zero), an optional `budget_window`,
  `expires_in_days` (required, 1 to #{@max_days}) and `raw_capture` (`nil`
  when not given: the instance default). Shared with
  `Ixway.Admin.Operations.HarnessBundleCreate`.
  """
  @spec cast_limits(args :: map()) :: {:ok, map()} | {:error, String.t()}
  def cast_limits(args) do
    with {:ok, project} <- project_ref(args),
         {:ok, budget} <- budget(args["budget_usd"]),
         {:ok, window} <- window(args["budget_window"]),
         {:ok, days} <- days(args["expires_in_days"]),
         {:ok, capture} <- requested(Map.get(args, "raw_capture")) do
      {:ok,
       project
       |> Map.merge(%{
         "budget_usd" => budget,
         "expires_in_days" => days,
         "raw_capture" => capture
       })
       |> then(&if(window, do: Map.put(&1, "budget_window", window), else: &1))}
    end
  end

  defp known_fields(args) do
    case Map.keys(args) -- @fields do
      [] ->
        :ok

      unknown ->
        {:error, "Unknown field: #{Enum.join(unknown, ", ")}."}
    end
  end

  defp name(name) when is_binary(name) do
    name = String.trim(name)

    if name != "" and String.length(name) <= 160,
      do: {:ok, name},
      else: {:error, "Give the key a name of at most 160 characters."}
  end

  defp name(_name), do: {:error, "Give the key a name."}

  defp project_ref(%{"project_id" => _, "project" => _}),
    do: {:error, "Name the project by project_id or project, not both."}

  defp project_ref(%{"project_id" => id}) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, %{"project_id" => id}}
      :error -> {:error, "project_id is not a project ID."}
    end
  end

  defp project_ref(%{"project" => slug}) when is_binary(slug) and slug != "",
    do: {:ok, %{"project" => slug}}

  defp project_ref(_args), do: {:error, "Name the project, by project_id or project (its slug)."}

  defp budget(nil), do: {:error, "A key created by a plan needs a budget_usd above zero."}

  defp budget(value) when is_number(value) or is_binary(value) do
    case Decimal.cast(value) do
      {:ok, amount} ->
        if Decimal.gt?(amount, 0),
          do: {:ok, amount |> Decimal.normalize() |> Decimal.to_string(:normal)},
          else: {:error, "budget_usd must be above zero."}

      :error ->
        {:error, "budget_usd must be a number of dollars."}
    end
  end

  defp budget(_value), do: {:error, "budget_usd must be a number of dollars."}

  defp window(nil), do: {:ok, nil}
  defp window(window) when window in @windows, do: {:ok, window}
  defp window(_window), do: {:error, "budget_window is daily, weekly or monthly."}

  defp days(days) when is_integer(days) and days >= 1 and days <= @max_days, do: {:ok, days}

  defp days(nil),
    do: {:error, "A key created by a plan needs expires_in_days, from 1 to #{@max_days}."}

  defp days(_days), do: {:error, "expires_in_days is a whole number from 1 to #{@max_days}."}

  defp requested(capture) when is_boolean(capture) or is_nil(capture), do: {:ok, capture}
  defp requested(_capture), do: {:error, "raw_capture is true or false."}

  @impl true
  def may_plan?(scope), do: Access.projects(scope, :credential_issue) != []

  @impl true
  def permitted?(scope, params), do: credential_permitted?(scope, params)

  @doc """
  The planning-time role check of an operation issuing a credential in the
  project `params` names: `credential_issue` there. A project that does not
  exist yet may only be one a `project.create` earlier in the plan creates,
  which `describe/3` confirms, so it needs whoever could create it
  (`Ixway.Admin.Operations.PlannedProject.authorized?/1`).
  """
  @spec credential_permitted?(scope :: Ixway.Accounts.Scope.t(), params :: map()) :: boolean()
  def credential_permitted?(scope, params) do
    case project(params) do
      %Project{id: id} -> Access.permitted_for?(scope, :credential_issue, id)
      nil -> PlannedProject.authorized?(scope)
    end
  end

  @impl true
  def describe(scope, params), do: describe(scope, params, [])

  @impl true
  def describe(scope, params, prior) do
    with {:ok, project} <- target_project(scope, params, prior),
         :ok <- name_free(params["name"]),
         {:ok, window} <- policy_check(project, params),
         {:ok, capture} <- capture(params) do
      {:ok,
       %{
         label: "Create inference key",
         target: "key " <> params["name"],
         before: "—",
         after:
           Enum.join(
             [
               params["name"],
               "project #{project.name}",
               "$#{params["budget_usd"]} #{window}",
               "expires in #{days_text(params["expires_in_days"])}",
               "raw capture #{if capture, do: "on", else: "off"}"
             ],
             " · "
           ),
         consequences:
           planned_consequence(project) ++ consequences(project, params, window, capture),
         fence:
           project
           |> project_fence()
           |> Map.merge(%{"name_free" => true, "raw_capture" => capture}),
         egress: []
       }}
    end
  end

  @impl true
  def apply(scope, params, %{"name_free" => true, "project_policy" => _digest} = pinned) do
    result =
      Repo.transact(fn ->
        with {:ok, project} <- locked_project(params),
             :ok <- project_fenced(project, pinned),
             :ok <- fence(params),
             {:ok, window} <- policy_check(project, params),
             {:ok, capture} <- capture_fenced(params, pinned),
             {:ok, key, token} <- Admin.create_key(scope, attrs(project, params, window, capture)) do
          {:ok, {project, key, token}}
        end
      end)

    case result do
      {:ok, {project, key, token}} ->
        {:ok,
         %{
           summary: "Created inference key #{key.name} in project #{project.name}.",
           reveal: %{label: "Inference key #{key.name}", value: token}
         }}

      {:error, reason} ->
        {:error, message(reason)}
    end
  end

  def apply(_scope, _params, _fence), do: {:error, :stale_revision}

  defp attrs(project, params, window, capture) do
    expires_at =
      DateTime.utc_now(:second) |> DateTime.add(params["expires_in_days"], :day)

    %{
      name: params["name"],
      project_id: project.id,
      budget_usd: Decimal.new(params["budget_usd"]),
      budget_window: window,
      expires_at: expires_at,
      raw_capture: capture
    }
  end

  defp fence(params) do
    if name_free(params["name"]) == :ok, do: :ok, else: {:error, :stale_revision}
  end

  @doc """
  The project a credential operation describes against: the active project
  `params` names, or, when none exists, the project a `project.create`
  earlier in the plan creates under that slug
  (`Ixway.Admin.Operations.PlannedProject`), for someone who could create it.
  """
  @spec target_project(scope :: Ixway.Accounts.Scope.t(), params :: map(), prior :: [map()]) ::
          {:ok, Project.t()} | {:error, String.t()}
  def target_project(scope, params, prior) do
    with {:error, message} <- fetch_project(params),
         do: planned_project(scope, params, prior, message)
  end

  # Only a slug can name a project that does not exist yet.
  defp planned_project(scope, %{"project" => slug}, prior, message) when is_binary(slug) do
    case PlannedProject.planned(prior, slug) do
      nil -> {:error, message}
      planned -> authorized_planned(scope, planned)
    end
  end

  defp planned_project(_scope, _params, _prior, message), do: {:error, message}

  defp authorized_planned(scope, planned) do
    if PlannedProject.authorized?(scope),
      do: {:ok, planned},
      else: {:error, "You may not issue credentials in a project this plan creates."}
  end

  @doc """
  The project part of a credential operation's fence: the project's
  credential policy digest, and for a project this plan creates (no id yet)
  `"created_in_plan"` with its slug.
  """
  @spec project_fence(project :: Project.t()) :: map()
  def project_fence(%Project{id: nil} = project),
    do: Map.put(PlannedProject.fence(project), "project_policy", policy_digest(project))

  def project_fence(project), do: %{"project_policy" => policy_digest(project)}

  @doc """
  At apply, whether `project` is still the project `project_fence/1` pinned:
  the same credential policy, and, for a project the plan creates, the one
  this plan created (its digest is compared as described, without the id it
  then lacked). `:stale_revision` or a sentence otherwise.
  """
  @spec project_fenced(project :: Project.t(), fence :: map()) ::
          :ok | {:error, :stale_revision | String.t()}
  def project_fenced(project, %{"created_in_plan" => _slug, "project_policy" => digest} = fence) do
    with :ok <- PlannedProject.check(project, fence) do
      if policy_digest(%{project | id: nil}) == digest, do: :ok, else: {:error, :stale_revision}
    end
  end

  def project_fenced(project, %{"project_policy" => digest}) do
    if policy_digest(project) == digest, do: :ok, else: {:error, :stale_revision}
  end

  @doc "A consequence naming a project the plan creates earlier, or none."
  @spec planned_consequence(project :: Project.t()) :: [String.t()]
  def planned_consequence(%Project{id: nil} = project),
    do: [
      "Project #{project.name} (#{project.slug}) is created earlier in this plan, with its " <>
        "default credential policy; the credential is issued in it once it exists."
    ]

  def planned_consequence(_project), do: []

  @doc """
  What a plan's credential must fit within: the project's lifetime, budget
  ceiling and window. Returns the budget window in force. The writer checks
  these again; refusing here names the limit.
  """
  @spec policy_check(project :: Project.t(), params :: map()) ::
          {:ok, String.t()} | {:error, String.t()}
  def policy_check(project, params) do
    window = params["budget_window"] || project.credential_budget_window || "monthly"

    if project.credential_max_days && params["expires_in_days"] > project.credential_max_days,
      do:
        {:error,
         "Project #{project.name} allows keys for at most #{project.credential_max_days} days."},
      else: budget_check(project, Decimal.new(params["budget_usd"]), window)
  end

  defp budget_check(%Project{credential_budget_usd: nil}, _budget, window), do: {:ok, window}

  defp budget_check(%Project{credential_budget_usd: ceiling} = project, budget, window) do
    cond do
      Decimal.gt?(budget, ceiling) ->
        {:error, "Project #{project.name} allows a key budget of at most $#{ceiling}."}

      window != project.credential_budget_window ->
        {:error,
         "Project #{project.name} sets key budgets per #{project.credential_budget_window} window."}

      true ->
        {:ok, window}
    end
  end

  defp consequences(project, params, window, capture) do
    [
      "You own the key. Anyone holding it can send requests as project #{project.name}, " <>
        models_text(project) <> ".",
      "Its budget of $#{params["budget_usd"]} #{window} is checked against approximate " <>
        "pre-request estimates and asynchronous spend counters, so it is not a hard dollar " <>
        "ceiling, and spend on models without a price is not counted against it.",
      "Rate limits follow the project's: #{project.credential_rpm_limit || "no limit on"} " <>
        "requests and #{project.credential_tpm_limit || "no limit on"} tokens per minute.",
      capture_consequence(capture),
      "The key is shown once, on the approval page, and never to the harness. " <>
        "It stops working in #{days_text(params["expires_in_days"])}."
    ]
  end

  @doc "The approval page's sentence on whether a plan-issued credential's bodies are stored."
  @spec capture_consequence(capture? :: boolean()) :: String.t()
  def capture_consequence(true),
    do:
      "Raw capture is on: raw request and response bodies sent with this key are stored " <>
        "under the instance's capture and retention settings."

  def capture_consequence(false),
    do: "Raw capture is off: raw request and response bodies sent with this key are not stored."

  defp models_text(%Project{allowed_models: nil}), do: "to any model the gateway serves"
  defp models_text(%Project{allowed_models: []}), do: "though the project allows no models yet"

  defp models_text(%Project{allowed_models: models}),
    do:
      "to the #{length(models)} #{if length(models) == 1, do: "model", else: "models"} its model list allows"

  defp days_text(1), do: "1 day"
  defp days_text(days), do: "#{days} days"

  @doc "A digest of the project's credential policy, as a plan's fence pins it."
  @spec policy_digest(project :: Project.t()) :: String.t()
  def policy_digest(project) do
    project
    |> Map.take([
      :id,
      :status,
      :credential_max_days,
      :credential_rpm_limit,
      :credential_tpm_limit,
      :credential_budget_usd,
      :credential_budget_window,
      :credential_allowed_intents,
      :allowed_models,
      :observe_only
    ])
    |> Map.update!(:credential_budget_usd, &(&1 && Decimal.to_string(&1, :normal)))
    |> Enum.sort()
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp name_free(name) do
    if Repo.exists?(from k in Key, where: k.name == ^name),
      do: {:error, "A key named #{name} already exists."},
      else: :ok
  end

  @doc "The active project `params` names by `project_id` or `project` (slug), or nil."
  @spec project(params :: map()) :: Project.t() | nil
  def project(params), do: Repo.one(from p in project_query(params), where: p.status == "active")

  defp project_query(%{"project_id" => id}), do: from(p in Project, where: p.id == ^id)
  defp project_query(%{"project" => slug}), do: from(p in Project, where: p.slug == ^slug)

  @doc "The active project `params` names, or a sentence saying none matches."
  @spec fetch_project(params :: map()) :: {:ok, Project.t()} | {:error, String.t()}
  def fetch_project(params) do
    case project(params) do
      %Project{} = project -> {:ok, project}
      nil -> {:error, "No active project matches #{params["project_id"] || params["project"]}."}
    end
  end

  @doc "The project `params` names, locked for update; `:stale_revision` unless still active."
  @spec locked_project(params :: map()) :: {:ok, Project.t()} | {:error, :stale_revision}
  def locked_project(params) do
    case Repo.one(lock(project_query(params), "FOR UPDATE")) do
      %Project{status: "active"} = project -> {:ok, project}
      _ -> {:error, :stale_revision}
    end
  end

  defp message(:stale_revision), do: :stale_revision
  defp message(:forbidden), do: :forbidden
  defp message(reason) when is_binary(reason), do: reason

  defp message({:credential_policy_exceeded, _violations}),
    do: "The key exceeds the project's credential policy."

  defp message(%Ecto.Changeset{errors: errors}) do
    case {Keyword.has_key?(errors, :name), errors[:raw_capture]} do
      {true, _capture} -> "A key with that name already exists."
      {false, {text, _}} -> text
      {false, nil} -> "The key could not be created."
    end
  end

  defp message(_reason), do: "The key could not be created."
end
