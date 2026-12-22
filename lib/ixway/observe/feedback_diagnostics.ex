defmodule Ixway.Observe.FeedbackDiagnostics do
  @moduledoc """
  An anonymous error log for a voluntary bug report. The ledger projection
  returns only minutes, fixed error categories and counts. Reading it requires
  current, organization-wide operational read access.
  """
  import Ecto.Query

  alias Ixway.{Access, Repo}
  alias Ixway.Accounts.Scope
  alias Ixway.Observe.RequestRecord

  @window_minutes 15

  @doc "Returns the permitted anonymous error summary for an optional feedback report."
  @spec recent_errors(scope :: Scope.t() | nil) :: map() | nil
  def recent_errors(scope) do
    scope = Access.current(scope)

    if scope && scope.role in ~w(owner operator) && Access.allowed?(scope, :operator_read) &&
         Access.read_population(scope) == :org do
      now = DateTime.utc_now()
      since = DateTime.add(now, -@window_minutes, :minute)

      events =
        from(r in RequestRecord,
          where: r.requested_at >= ^since and r.requested_at <= ^now,
          where: r.status in ["gateway_error", "upstream_error"] or r.http_status == 429,
          select: %{
            minute:
              selected_as(
                type(fragment("date_trunc('minute', ?)", r.requested_at), :utc_datetime_usec),
                :minute
              ),
            category:
              selected_as(
                fragment(
                  "CASE WHEN ? = 429 THEN 'rate_limited' ELSE ? END",
                  r.http_status,
                  r.status
                ),
                :category
              ),
            count: count()
          },
          group_by: [selected_as(:minute), selected_as(:category)],
          order_by: [desc: selected_as(:minute), asc: selected_as(:category)]
        )
        |> Repo.all()
        |> Enum.map(fn event ->
          %{
            minutes_ago: DateTime.diff(now, event.minute, :minute),
            category: event.category,
            count: event.count
          }
        end)

      %{window_minutes: @window_minutes, events: events}
    end
  end
end
