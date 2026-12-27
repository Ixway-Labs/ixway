defmodule Ixway.Efficiency.Rollup do
  @moduledoc """
  How widely a finding type is shared among the people using one harness
  (ADR-0305), for organization-wide readers only.

  Admission is `Ixway.Access.read_population/1 == :org`: an owner, operator,
  leader, finance or security reader who is not limited to a unit. Project
  administrators, analysts, members and automation identities are refused. The
  personal pages and the control MCP never call this module.

  A row says that a type was found in the work of at least so many people on a
  harness. It is written to give nobody away:

    * at least `max(5, insights.min_group_size)` people, rounded up to a
      multiple of five so the setting cannot be stepped to find the count, and
      at least a quarter of the people active on the harness;
    * at least three people active on the harness without the finding. "Nearly
      everybody" is withheld, and a reader who knows they are one of the
      unaffected still cannot tell who the others are;
    * the count is rounded down to a multiple of five and the share is a band;
    * only projects detection analyzes now count, up to where a scan for the type
      had finished reading them before the cutoff below. People whose work was
      not looked at are not "unaffected";
    * rows cover sessions started in the thirty days before the last UTC
      midnight and findings stored before it, so new work does not move a row
      during the day. Privacy mode, switching a project and expiry still can;
    * no names, projects, units, money or examples;
    * one fixed window, no filters, and no total or "other" row, so a withheld
      group cannot be found by subtraction. A withheld group leaves no trace.

  Only personal keys count as people. Keys and projects in privacy mode count
  neither as affected nor as active. Rows are computed at read time and stored
  nowhere.
  """
  alias Ixway.{Access, Repo}
  alias Ixway.Efficiency.Purge
  alias Ixway.Query.ReadPolicy

  @window_days 30
  @least_people 5
  @least_unaffected 3
  @step 5

  @typedoc "At least `people` people on `harness` had this finding; `share` is a band of those active."
  @type row :: %{
          type_id: String.t(),
          harness: String.t(),
          people: pos_integer(),
          share: :quarter | :half | :three_quarters
        }

  # Every active harness session of the window is one (person, harness) pair for
  # each type whose scan had reached it before the cutoff ($5). The pairs with a
  # finding are the subset whose requests are its evidence.
  @sql """
  WITH scanned AS (
    SELECT project_id, coalesce(options->>'type_id', 'ixway.tool_result_replay') AS type_id,
           max(window_end) AS until
    FROM efficiency_scans
    WHERE mode = 'incremental' AND status = 'complete' AND completed_at < $5
    GROUP BY 1, 2
  ), people AS (
    SELECT k.id AS key_id, k.owner_user_id AS person, scanned.type_id, scanned.until AS scanned_until
    FROM virtual_keys k
    JOIN projects p ON p.id = k.project_id AND p.status = 'active' AND NOT p.privacy_mode
    JOIN efficiency_schedules c ON c.project_id = p.id AND coalesce(c.enabled, $6)
    JOIN scanned ON scanned.project_id = p.id
    WHERE k.custody_kind = 'personal' AND k.owner_user_id IS NOT NULL AND NOT k.privacy_mode
  ), active AS (
    SELECT people.type_id, s.harness, count(DISTINCT people.person) AS people
    FROM people JOIN sessions s ON s.virtual_key_id = people.key_id
    WHERE s.started_at >= $1 AND s.started_at < least($5, people.scanned_until)
      AND s.harness IS NOT NULL AND s.harness <> 'other'
    GROUP BY people.type_id, s.harness
  ), affected AS (
    SELECT f.type_id, s.harness, count(DISTINCT people.person) AS people
    FROM people
    JOIN efficiency_findings f ON f.virtual_key_id = people.key_id AND f.type_id = people.type_id
      AND f.last_seen_at >= $1
    JOIN efficiency_occurrences o ON o.finding_id = f.id AND o.requested_at >= $1 AND o.inserted_at < $5
    JOIN gateway_requests r ON r.id = o.request_id AND r.virtual_key_id = people.key_id
    JOIN sessions s ON s.id = r.derived_session_id
    WHERE s.started_at >= $1 AND s.started_at < least($5, people.scanned_until)
      AND s.harness IS NOT NULL AND s.harness <> 'other'
    GROUP BY f.type_id, s.harness
  )
  SELECT affected.type_id, affected.harness, affected.people, active.people
  FROM affected JOIN active USING (type_id, harness)
  WHERE affected.people >= $2 AND affected.people * 4 >= active.people
    AND active.people - affected.people >= $4
  ORDER BY affected.people / $3 DESC, affected.type_id, affected.harness
  """

  @doc "The days one roll-up covers. The window is fixed: see the module documentation."
  @spec window_days() :: pos_integer()
  def window_days, do: @window_days

  @doc "Whether the caller reads the whole organization now, and so may see roll-ups."
  @spec admitted?(caller :: term()) :: boolean()
  def admitted?(caller) do
    current = Access.current(caller)
    policy = ReadPolicy.current()

    not is_nil(current) and policy["query.enabled"] and policy["efficiency.detection"] != "off" and
      Access.read_population(current) == :org
  end

  @doc """
  The shared patterns as of the last UTC midnight before `now`, widest first,
  with the fewest people a row may stand for. Admission is checked again after
  the read.
  """
  @spec read(caller :: term(), now :: DateTime.t()) ::
          {:ok, %{rows: [row()], least_people: pos_integer()}} | {:error, :forbidden}
  def read(caller, now \\ DateTime.utc_now()) do
    if admitted?(caller) do
      policy = ReadPolicy.current()
      least = least_people(policy["insights.min_group_size"])
      every_project = policy["efficiency.detection"] == "all"
      # A half-finished deletion would make people without findings look unaffected.
      rows = if Purge.pending?(), do: [], else: rows(least, every_project, now)
      result = %{rows: rows, least_people: least}
      if admitted?(caller), do: {:ok, result}, else: {:error, :forbidden}
    else
      {:error, :forbidden}
    end
  end

  defp least_people(group_size) do
    least = max(@least_people, group_size)
    div(least + @step - 1, @step) * @step
  end

  defp rows(least, every_project, now) do
    until = now |> DateTime.to_date() |> NaiveDateTime.new!(~T[00:00:00])
    since = NaiveDateTime.add(until, -@window_days, :day)
    params = [since, least, @step, @least_unaffected, until, every_project]

    for [type_id, harness, people, active] <- Repo.query!(@sql, params).rows do
      %{
        type_id: type_id,
        harness: harness,
        people: div(people, @step) * @step,
        share: share(people, active)
      }
    end
  end

  defp share(people, active) when people * 4 >= active * 3, do: :three_quarters
  defp share(people, active) when people * 2 >= active, do: :half
  defp share(_people, _active), do: :quarter
end
