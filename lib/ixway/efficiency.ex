defmodule Ixway.Efficiency do
  @moduledoc """
  Experimental, scoped Efficiency Insights (ADR-0201, ADR-0203).

  The public boundary accepts the authenticated account caller, never a project
  name or content digest as authority. Ixway looks for findings on the
  organization's behalf (`Ixway.Efficiency.Detection`), and each reader sees the
  part of the results `Ixway.Efficiency.Scope` admits them to (ADR-0305). Analysis
  is a bounded Oban job; no settlement or proxy process calls this module. Type, method/config, evidence,
  assessment and human review revisions are independent.

  `issues/2`, `issue/2` and `review_issue/3` serve consolidated recommendations.
  The original `list/2`, `get/2` and `review/3` retain example-level access and
  review history for compatibility and evidence drilldown.

  `:type_id` selects which registered `Ixway.Efficiency.Method` a scan or
  analysis runs (replay by default). The `"builtin"` source is always that
  type's own method. Other sources are compiled `Detector` implementations
  configured under `:sources` on this module. A source
  sees a metadata snapshot, and its candidates are checked against
  locally recomputed measurements. This is not an external transport or consent
  contract. This initial contract cannot import generated prose or savings.
  """
  import Ecto.Query
  alias Ixway.{Access, Commands, Repo}

  alias Ixway.Efficiency.{
    Catalog,
    Detection,
    Finding,
    Method,
    Presentation,
    Reader,
    Scans,
    Scope,
    Store
  }

  alias Ixway.Query.Scope, as: QueryScope

  @spec issues(term(), keyword()) :: {:ok, [map()]} | {:error, atom()}
  defdelegate issues(caller, opts \\ []), to: Ixway.Efficiency.Issues, as: :list

  @doc """
  The findings behind the recommendations `issues/2` would list, of every
  type: counts by type, requests per day, each finding's own evidence and
  re-sent result figures. Same options.
  """
  @spec overview(caller :: term(), opts :: keyword()) :: {:ok, map()} | {:error, atom()}
  defdelegate overview(caller, opts \\ []), to: Ixway.Efficiency.Overview, as: :read

  @doc "The Findings page's recommendations and overview from shared evidence reads."
  @spec findings_page(caller :: term(), opts :: keyword()) :: {:ok, map()} | {:error, atom()}
  defdelegate findings_page(caller, opts \\ []), to: Ixway.Efficiency.Overview, as: :read_page

  @doc "Each registered type's display name, as the finding library titles it."
  @spec type_labels() :: %{String.t() => String.t()}
  defdelegate type_labels(), to: Ixway.Efficiency.Overview

  @doc "The people whose recommendations the caller may filter by; empty for an own-only reader."
  @spec people(caller :: term(), opts :: keyword()) :: [{String.t(), String.t()}]
  defdelegate people(caller, opts \\ []), to: Ixway.Efficiency.Issues

  @spec issue(term(), String.t()) :: {:ok, map()} | {:error, atom()}
  defdelegate issue(caller, id), to: Ixway.Efficiency.Issues, as: :get

  @spec review_issue(term(), String.t(), map()) :: {:ok, map()} | {:error, atom()}
  defdelegate review_issue(caller, id, attrs), to: Ixway.Efficiency.Issues, as: :review

  @doc "Preview a library template or export an authorized metadata summary for a harness."
  @spec improvement_prompt(term(), :type | :issue | :finding, String.t()) ::
          {:ok, map()} | {:error, atom()}
  defdelegate improvement_prompt(caller, kind, id),
    to: Ixway.Efficiency.PromptDelivery,
    as: :preview

  @doc "Lists the shipped detection methods for a current caller."
  @spec library(caller :: term()) :: {:ok, [map()]} | {:error, atom()}
  def library(caller) do
    if Access.current(caller), do: {:ok, Catalog.definitions()}, else: {:error, :forbidden}
  end

  @doc "Lists recent findings in the projects the caller can inspect, newest first."
  @spec list(caller :: term(), opts :: keyword()) :: {:ok, [map()]} | {:error, atom()}
  def list(caller, opts \\ []) do
    scope = Scope.for_caller(caller, Keyword.get(opts, :project_id))
    projects = scope.projects
    limit = Keyword.get(opts, :limit, 25)

    if is_integer(limit) and limit in 1..50 do
      cutoff = DateTime.add(DateTime.utc_now(), -30, :day)

      # Visibility is applied before LIMIT, so one person's results cannot be
      # displaced by other owners' findings in the same project.
      query =
        from f in Finding,
          join: k in subquery(Scope.visible_keys(scope, projects)),
          on: k.id == f.virtual_key_id and k.project_id == f.project_id,
          where: f.project_id in ^projects and f.last_seen_at >= ^cutoff,
          order_by: [desc: f.last_seen_at, desc: f.id],
          limit: ^limit

      query =
        if Keyword.get(opts, :status) in ~w(open reviewed dismissed resolved),
          do: where(query, [f], f.review_state == ^opts[:status]),
          else: query

      rows =
        Repo.all(query)
        |> Enum.filter(&Scope.key_visible?(scope, &1.project_id, &1.virtual_key_id))
        |> Enum.map(&Presentation.finding(QueryScope.restrict(scope, [&1.project_id]), &1))

      deliver(scope, {:ok, rows})
    else
      {:error, :invalid_limit}
    end
  end

  @doc "Rechecks access before returning a finding and its retained evidence."
  @spec get(caller :: term(), id :: String.t()) :: {:ok, map()} | {:error, atom()}
  def get(caller, id) do
    with {:ok, scope, row} <- fetch(caller, id) do
      deliver(scope, {:ok, Presentation.detail(scope, row)})
    end
  end

  @doc "Reads one occurrence under the caller's current content policy."
  @spec evidence(caller :: term(), id :: String.t(), occurrence_id :: String.t()) ::
          {:ok, map()} | {:error, atom()}
  def evidence(caller, id, occurrence_id) do
    with {:ok, scope, row} <- fetch(caller, id) do
      result = Presentation.evidence(scope, row, occurrence_id)
      delivered = deliver(scope, result)

      Access.audit(
        scope.caller,
        :content_read,
        id,
        if(match?({:ok, _}, delivered), do: :allowed, else: :denied),
        %{project_id: row.project_id}
      )

      delivered
    end
  end

  @doc false
  @spec fetch(caller :: term(), id :: String.t()) ::
          {:ok, QueryScope.t(), Finding.t()} | {:error, atom()}
  def fetch(caller, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Finding{} = row <- Repo.get(Finding, id),
         true <-
           DateTime.compare(row.last_seen_at, DateTime.add(DateTime.utc_now(), -30, :day)) != :lt,
         scope = Scope.for_caller(caller, row.project_id),
         true <- Scope.key_visible?(scope, row.project_id, row.virtual_key_id) do
      {:ok, scope, row}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Asks Ixway to scan the project now with the selected method and window. This
  needs permission to configure the project and detection to be on for it; what
  the caller may see of the results does not matter.
  """
  @spec enqueue(caller :: term(), project_id :: String.t(), opts :: keyword()) ::
          {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(caller, project_id, opts \\ []) do
    Commands.run(
      caller,
      &Scans.manager?(&1, project_id),
      fn ->
        enqueue_job(caller, project_id, opts)
      end,
      fn -> {:error, :forbidden} end,
      %{action: :efficiency_scan, project_id: project_id}
    )
  end

  @doc "Queue one manual scan of every registered type; stops at the first refusal."
  @spec enqueue_all(caller :: term(), project_id :: String.t()) ::
          {:ok, [Oban.Job.t()]} | {:error, term()}
  def enqueue_all(caller, project_id) do
    Enum.reduce_while(Method.type_ids(), {:ok, []}, fn type_id, {:ok, jobs} ->
      case enqueue(caller, project_id, type_id: type_id) do
        {:ok, job} -> {:cont, {:ok, jobs ++ [job]}}
        error -> {:halt, error}
      end
    end)
  end

  defp enqueue_job(caller, project_id, opts),
    do: Scans.enqueue_manual(caller, project_id, opts)

  @spec coverage(term(), String.t()) :: {:ok, map()} | {:error, atom()}
  defdelegate coverage(caller, project_id), to: Scans

  @spec configure_schedule(term(), String.t(), keyword()) :: {:ok, map()} | {:error, atom()}
  defdelegate configure_schedule(caller, project_id, opts),
    to: Scans,
    as: :configure

  @doc """
  Runs one bounded analysis now and validates the proposed findings before
  import. It needs the same permission as `enqueue/3`, reads as detection, and
  returns only the finding IDs the caller may open.
  """
  @spec analyze(caller :: term(), project_id :: String.t(), opts :: keyword()) ::
          {:ok, map()} | {:error, term()}
  def analyze(caller, project_id, opts \\ []) do
    source = Keyword.get(opts, :source, "builtin")

    sources =
      Application.get_env(:ixway, __MODULE__, [])
      |> Keyword.get(:sources, %{})

    with {:ok, method} <- Method.fetch(Keyword.get(opts, :type_id)),
         module when is_atom(module) and not is_nil(module) <-
           if(source == "builtin", do: method, else: Map.get(sources, source)),
         true <- Scans.manager?(caller, project_id),
         {:ok, snapshot} <- Reader.read(project_id, opts) do
      candidates = module.candidates(snapshot, snapshot.config)
      persist_analysis(caller, snapshot, candidates, source)
    else
      false -> {:error, :forbidden}
      nil -> {:error, :unknown_source}
      :error -> {:error, :unknown_type}
      error -> error
    end
  end

  defp persist_analysis(caller, snapshot, candidates, source) do
    project_id = snapshot.project_id
    # Expensive selection runs outside the global authority lock. The short
    # import rechecks current authority and every occurrence under that lock.
    Commands.run(
      caller,
      &(Scans.manager?(&1, project_id) and Detection.storable?(project_id)),
      fn ->
        Repo.query!("SET LOCAL statement_timeout = '5000ms'")
        Repo.query!("SET LOCAL lock_timeout = '1000ms'")

        %{rows: [[locked]]} =
          Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1, 182))", [
            "efficiency:" <> project_id
          ])

        if locked,
          do: import_analysis(caller, snapshot, candidates, source),
          else: {:error, :busy}
      end,
      fn -> {:error, :forbidden} end,
      %{action: :efficiency_scan, project_id: project_id}
    )
  end

  defp import_analysis(caller, snapshot, candidates, source) do
    current = Access.current(caller)

    with {:ok, result} <- Store.persist(snapshot, candidates, source, current.actor_id) do
      visible =
        Scope.visible_keys(Scope.for_caller(current, snapshot.project_id), [snapshot.project_id])

      ids =
        Repo.all(
          from f in Finding,
            join: k in subquery(visible),
            on: k.id == f.virtual_key_id,
            where: f.id in ^result.finding_ids,
            select: f.id
        )

      {:ok, %{result | finding_ids: Enum.filter(result.finding_ids, &(&1 in ids))}}
    end
  end

  @spec review(caller :: term(), id :: String.t(), attrs :: map()) ::
          {:ok, map()} | {:error, atom()}
  defdelegate review(caller, id, attrs), to: Ixway.Efficiency.Reviews, as: :record

  @spec compare(caller :: term(), id :: String.t(), attrs :: map()) ::
          {:ok, map()} | {:error, atom()}
  defdelegate compare(caller, id, attrs), to: Ixway.Efficiency.Reviews

  @doc false
  @spec deliver(scope :: QueryScope.t(), result :: term()) :: term()
  def deliver(scope, result),
    do: if(QueryScope.current?(scope), do: result, else: {:error, :forbidden})
end
