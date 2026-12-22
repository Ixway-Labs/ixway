defmodule Ixway.Observe.TrafficScope do
  @moduledoc """
  Two request-grain filters for the readers that start from
  `gateway_requests` (`as: :request`): the request's project, by slug, and
  the harness of the session it was derived into. `Ixway.Query.Bindings`
  binds both, as correlated `EXISTS` scopes, on the `:insights` and
  `:composition` sets the Agents reports compose, so one clause narrows
  every reading of the bill of materials alike.

  `Ixway.Query.Filter.Ecto` passes a positive operator only and wraps
  `neq`, `nin` and `exists false` in `NOT EXISTS`.

    * **Project** matches `projects.slug` for the request's own
      `project_id`, the column the `(project_id, application_name,
      requested_at)` index leads with. A filter names a project; it confers
      nothing. Which projects a reader may name is the page's question.
    * **Harness** matches `sessions.harness` for the request's
      `derived_session_id`. A request derivation has not yet reached has no
      session, so it has no harness: a positive harness clause leaves out
      the newest traffic until derivation catches up, and a negative one
      keeps it. The harness is the session's, decided from its opening
      request (`Ixway.Observe.Harness`), and client-reported.

  Neither is a column of a request row, so a broadcast row cannot be
  matched against either in memory (`Ixway.Query.Filter.matches?/2`).
  """

  import Ecto.Query

  alias Ixway.Execution.Project
  alias Ixway.Observe.Session
  alias Ixway.Query.Filter

  @doc "The request's project, where its slug satisfies the clause; correlated to `:request`."
  @spec project_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  def project_scope(op, value) do
    from(p in Project,
      as: :scope_project,
      where: p.id == parent_as(:request).project_id,
      select: 1
    )
    |> where(^Filter.Ecto.clause(op, :scope_project, :slug, value))
  end

  @doc "The request's derived session, where its harness satisfies the clause; correlated to `:request`."
  @spec harness_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  def harness_scope(op, value) do
    from(s in Session,
      as: :scope_session,
      where: s.id == parent_as(:request).derived_session_id,
      select: 1
    )
    |> where(^Filter.Ecto.clause(op, :scope_session, :harness, value))
  end
end
