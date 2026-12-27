defmodule Ixway.Efficiency.Detection do
  @moduledoc """
  The organization's own authority to look for findings (ADR-0305).

  Detection asks one question: may Ixway analyze this project's traffic? The
  answer is the `efficiency.detection` setting, the project's own on/off
  choice, and privacy mode (ADR-0280). It never consults a person's grants, the
  `insights.*` display settings or `query.enabled`; `Ixway.Efficiency.Scope`
  applies those when somebody reads a result.

  | Setting | Projects analyzed |
  |---|---|
  | `all` | every active project that is not turned off |
  | `selected` | only projects somebody turned on |
  | `off` | none; stored results are deleted by `Ixway.Efficiency.Purge` |

  Detection acts as `actor/0`. That identity exists to label audit entries: it
  resolves to no current account, so `Ixway.Access` grants it nothing. One
  installation serves one organization, and every query here starts from that
  installation's own projects.
  """
  import Ecto.Query
  alias Ixway.{Access, Commands, Repo}
  alias Ixway.Accounts.Scope, as: AccountScope
  alias Ixway.Efficiency.{Purge, Schedule}
  alias Ixway.Execution.Project
  alias Ixway.Observe.RequestRecord
  alias Ixway.Operator.Settings

  @setting "efficiency.detection"
  # Evidence is kept for thirty days. Anchors may precede it, so detection
  # reads the same ninety days the default read policy allows.
  @lookback_days 90

  @typedoc "Why a project is or is not analyzed."
  @type state :: :on | :project_off | :not_selected | :private | :organization_off | :unavailable

  @doc "The organization-wide setting that turns detection on or off."
  @spec setting() :: String.t()
  def setting, do: @setting

  @doc "The setting's current value, read from the primary store."
  @spec mode() :: String.t()
  def mode, do: Settings.current_resolution(@setting).value

  @doc "The audit identity of unattended detection. It holds no authority."
  @spec actor() :: AccountScope.t()
  def actor, do: %AccountScope{actor_type: :detection, role: "efficiency_detection"}

  @doc "Whether detection may analyze the project now."
  @spec active?(project_id :: String.t()) :: boolean()
  def active?(project_id), do: state(project_id) == :on

  @doc """
  Whether results may be stored for the project now: detection may analyze it
  and no deletion of earlier results is waiting. A scan queued before detection
  was turned off can therefore write nothing the deletion would miss.
  """
  @spec storable?(project_id :: String.t()) :: boolean()
  def storable?(project_id), do: active?(project_id) and not Purge.pending?()

  @doc "Whether the project is analyzed, and what decides it."
  @spec state(project_id :: String.t()) :: state()
  def state(project_id) do
    with {:ok, id} <- Ecto.UUID.cast(project_id),
         %{status: "active"} = project <- project(id) do
      state(mode(), project)
    else
      _ -> :unavailable
    end
  end

  defp state("off", _project), do: :organization_off
  defp state(_mode, %{private: true}), do: :private
  defp state(_mode, %{enabled: false}), do: :project_off
  defp state("selected", %{enabled: nil}), do: :not_selected
  defp state(_mode, _project), do: :on

  defp project(id) do
    Repo.one(
      from p in Project,
        left_join: s in Schedule,
        on: s.project_id == p.id,
        where: p.id == ^id,
        select: %{status: p.status, private: p.privacy_mode, enabled: s.enabled}
    )
  end

  @doc "One page of project IDs detection may analyze, in ID order after `after_id`."
  @spec projects(after_id :: String.t() | nil, limit :: pos_integer()) :: [String.t()]
  def projects(after_id, limit) do
    query =
      from p in Project,
        left_join: s in Schedule,
        on: s.project_id == p.id,
        where: p.status == "active" and not p.privacy_mode,
        order_by: p.id,
        limit: ^limit,
        select: p.id

    query = if after_id, do: where(query, [p], p.id > ^after_id), else: query

    case mode() do
      "all" -> query |> where([_p, s], is_nil(s.enabled) or s.enabled) |> Repo.all()
      "selected" -> query |> where([_p, s], s.enabled) |> Repo.all()
      "off" -> []
    end
  end

  @doc """
  The project's analyzable requests: every custody kind, without keys in
  privacy mode. Callers check `active?/1`; this query decides no policy.
  """
  @spec requests(project_id :: String.t()) :: Ecto.Query.t()
  def requests(project_id) do
    since = DateTime.add(DateTime.utc_now(), -@lookback_days, :day)

    from r in RequestRecord,
      as: :request,
      join: k in "virtual_keys",
      as: :custody_key,
      on: k.id == r.virtual_key_id and k.project_id == r.project_id,
      join: p in "projects",
      on: p.id == r.project_id and p.status == "active" and not p.privacy_mode,
      where: r.project_id == ^project_id and r.requested_at >= ^since,
      where: not k.privacy_mode and k.custody_kind in ["personal", "service", "system"]
  end

  @doc """
  Runs `fun` in a transaction that rechecks detection while authority and
  settings cannot change. The lock is shared, so projects commit side by side;
  a person changing the setting takes it exclusively and waits for them.
  """
  @spec commit(project_id :: String.t(), fun :: (-> result)) :: result | {:error, :forbidden}
        when result: term()
  def commit(project_id, fun) when is_function(fun, 0) do
    {:ok, result} =
      Repo.transaction(fn ->
        Access.shared_lock!()

        if Commands.writable?() and storable?(project_id),
          do: fun.(),
          else: {:error, :forbidden}
      end)

    result
  end

  @doc "Records unattended work under the detection identity."
  @spec audit(action :: atom(), project_id :: String.t() | nil) :: :ok
  def audit(action, project_id) do
    {:ok, _} = Access.audit(actor(), action, nil, :allowed, %{project_id: project_id})
    :ok
  end
end
