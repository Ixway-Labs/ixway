defmodule Ixway.Batches.Workload do
  @moduledoc """
  Project-scoped operational counts for accepted durable work.

  Counts expose no job, key, user, model or content identifiers. Current work
  is unbounded by arrival date; outcomes cover a window inside the retained
  seven days (`Ixway.Batches.RetentionWorker` deletes older submissions), the
  whole seven by default. `retention_days/0` is that bound, so a page offers
  only windows the data can answer.
  Project authority is resolved before SQL. No result is decrypted or priced
  here: scheduling estimates and observed spend have different populations.
  """
  import Ecto.Query
  alias Ixway.{Access, Repo}
  alias Ixway.Batches.{Batch, Item, Visibility}

  @retention_days 7

  # The item's status changed in `[since, until)`; a nil `until` is open.
  defmacrop in_window(item, since, until) do
    quote do
      fragment(
        "(? >= ? AND (? IS NULL OR ? < ?))",
        unquote(item).updated_at,
        type(^unquote(since), :utc_datetime_usec),
        type(^unquote(until), :utc_datetime_usec),
        unquote(item).updated_at,
        type(^unquote(until), :utc_datetime_usec)
      )
    end
  end

  @doc "How many days of outcomes the store keeps: the longest window `snapshot/3` can answer."
  @spec retention_days() :: pos_integer()
  def retention_days, do: @retention_days

  @doc "Backlog now and the outcomes of the retained seven days."
  @spec snapshot(scope :: struct(), now :: DateTime.t()) :: map()
  def snapshot(scope, now \\ DateTime.utc_now()),
    do: snapshot(scope, now, {DateTime.add(now, -@retention_days, :day), nil})

  @doc """
  Backlog now and the outcomes whose status changed in `{since, until}`:
  `until` nil for a window still open at `now`. The backlog columns
  (pending, running, expiring, expired attempts, oldest pending) are current
  state whatever the window; completed, unsuccessful and cancelled count only
  inside it. A `since` older than `retention_days/0` reads what is retained.
  """
  @spec snapshot(
          scope :: struct(),
          now :: DateTime.t(),
          bounds :: {since :: DateTime.t(), until :: DateTime.t() | nil}
        ) :: map()
  def snapshot(scope, now, {since, until}) do
    Access.pass(fn ->
      projects = Visibility.projects(scope)

      rows =
        Repo.all(
          from([item: i, batch: b, key: k] in retained_requests(scope, since, now),
            group_by: k.project_id,
            select: %{
              id: k.project_id,
              pending: filter(count(i.id), i.state == "pending"),
              running: filter(count(i.id), i.state == "running"),
              expiring:
                filter(
                  count(i.id),
                  i.state == "pending" and b.expires_at > ^now and
                    b.expires_at <= ^DateTime.add(now, 300)
                ),
              overdue: filter(count(i.id), i.state == "pending" and b.expires_at <= ^now),
              oldest: filter(min(b.inserted_at), i.state == "pending"),
              completed:
                filter(count(i.id), i.state == "completed" and in_window(i, since, until)),
              failed:
                filter(
                  count(i.id),
                  i.state in ["failed", "interrupted", "expired", "unauthorized"] and
                    in_window(i, since, until)
                ),
              cancelled:
                filter(count(i.id), i.state == "cancelled" and in_window(i, since, until))
            }
          ),
          timeout: 2_000
        )
        |> Map.new(&{&1.id, &1})

      empty = %{
        pending: 0,
        running: 0,
        expiring: 0,
        overdue: 0,
        oldest: nil,
        completed: 0,
        failed: 0,
        cancelled: 0
      }

      projects =
        Enum.map(projects, fn project ->
          project
          |> Map.merge(Map.get(rows, project.id, empty))
          |> Map.put(
            :metadata,
            Access.allowed?(scope, :people_read, project.id) and
              Access.allowed?(scope, :query_read, project.id)
          )
        end)

      %{at: now, since: since, projects: projects, unit_limited: Visibility.unit_limited?(scope)}
    end)
  end

  # A submission older than the retention bound is gone; one inside it can
  # hold an item whose status changed inside a narrower window.
  defp retained_requests(scope, since, now) do
    retained = Enum.min([since, DateTime.add(now, -@retention_days, :day)], DateTime)

    from i in Item,
      as: :item,
      join: b in Batch,
      as: :batch,
      on: b.id == i.batch_id,
      join: k in subquery(Visibility.keys(scope, :aggregate)),
      as: :key,
      on: k.id == type(b.key_id, :binary_id),
      where:
        i.state in ["pending", "running"] or
          (i.updated_at >= ^since and b.inserted_at >= ^retained)
  end
end
