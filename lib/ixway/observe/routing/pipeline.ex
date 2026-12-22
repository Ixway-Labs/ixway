defmodule Ixway.Observe.Routing.Pipeline do
  @moduledoc """
  What a routing profile did over a window, step by step, from the decisions
  settlement recorded (ADR-0249 decision 2): how requests arrived, which
  models were excluded and why, whether the strategy decided, declined or
  fell back (with the reason), how often the requested floor was put back,
  how often a session pin chose, and where requests were dispatched.

  ## Decided means no fallback

  Enforced mode stamps `reason: strategy` on every ranking, including one
  whose replay carries a fallback (ADR-0088), so this reads the replay: a
  strategy decided only where `strategy.replay.fallback` is null. A bare
  decline is recorded as the fallback `declined`; every other fallback
  reason is the strategy's own token, counted as it was written.

  `declining?/1` is the flag the editor shows, and Setup shows the same one
  (`Ixway.Observe.Routing.declines_most?/1`): an Enforced profile that
  decided under half of at least ten requests in the window. Its mode says
  Enforced while its traffic follows declared order, which is the failure
  ADR-0249 opens with.

  ## A Task intent profile's lanes

  `tasks/2` reads the same window for the flow's lanes (ADR-0288 decision
  7): Task intent's own replay records, grouped by the recorded label, its
  source, the fallback and the mode. It counts what was recorded and
  nothing else: never a request's text, a header value, a session or a key,
  and nothing about whether a label was right.

  Off the request path; a handful of grouped reads over one window.
  """

  import Ecto.Query

  alias Ixway.Observe.Routing
  alias Ixway.Repo

  @window_days 7

  @type target :: %{String.t() => String.t()}

  @type summary :: %{
          requests: non_neg_integer(),
          since: DateTime.t(),
          named_by: [{String.t(), non_neg_integer()}],
          excluded: %{requests: non_neg_integer(), reasons: [{String.t(), non_neg_integer()}]},
          strategy: %{
            ranked: non_neg_integer(),
            enforced: non_neg_integer(),
            decided: non_neg_integer(),
            declined: non_neg_integer(),
            fell_back: [{String.t(), non_neg_integer()}],
            agreed: non_neg_integer()
          },
          floor_reinstated: non_neg_integer(),
          pinned: non_neg_integer(),
          failover: non_neg_integer(),
          dispatched: [{target(), non_neg_integer()}],
          enforced: Routing.enforced_outcome() | nil
        }

  @type tasks :: %{
          since: DateTime.t(),
          decisions: non_neg_integer(),
          modes: %{optional(String.t()) => non_neg_integer()},
          lanes: %{
            optional(String.t()) => %{
              requests: non_neg_integer(),
              sources: [{String.t(), non_neg_integer()}]
            }
          },
          fell_back: non_neg_integer(),
          fallbacks: [{String.t(), non_neg_integer()}]
        }

  @doc "The window's length in days: what the editor's strip and the flow call the last seven days."
  @spec window_days() :: pos_integer()
  def window_days, do: @window_days

  @doc "The start of the default window: seven days ago."
  @spec default_since() :: DateTime.t()
  def default_since, do: DateTime.add(DateTime.utc_now(), -@window_days * 86_400, :second)

  @doc "One profile's steps over the window starting at `since`."
  @spec profile(intent :: String.t(), since :: DateTime.t() | nil) :: summary()
  def profile(intent, since \\ nil) when is_binary(intent) do
    since = since || default_since()
    rows = scoped(intent, since)

    counts =
      Repo.one(
        from r in rows,
          select: %{
            requests: count(r.id),
            ranked:
              filter(
                count(r.id),
                fragment("?->'strategy'->>'module' IS NOT NULL", r.routing_decision)
              ),
            enforced:
              filter(
                count(r.id),
                fragment("?->'strategy'->>'mode' = 'enforce'", r.routing_decision)
              ),
            decided:
              filter(
                count(r.id),
                fragment(
                  "?->'strategy'->>'module' IS NOT NULL AND ?->'strategy'->'replay'->>'fallback' IS NULL",
                  r.routing_decision,
                  r.routing_decision
                )
              ),
            declined:
              filter(
                count(r.id),
                fragment(
                  "?->'strategy'->'replay'->>'fallback' = 'declined'",
                  r.routing_decision
                )
              ),
            agreed:
              filter(
                count(r.id),
                fragment("?->'strategy'->>'agrees' = 'true'", r.routing_decision)
              ),
            floor:
              filter(
                count(r.id),
                fragment("?->'constraints'->>'floor_reinstated' IS NOT NULL", r.routing_decision)
              ),
            pinned:
              filter(count(r.id), fragment("?->>'reason' = 'session_pin'", r.routing_decision)),
            failover:
              filter(
                count(r.id),
                fragment(
                  "jsonb_array_length(coalesce(?->'attempts', '[]'::jsonb)) > 1",
                  r.routing_decision
                )
              ),
            excluded:
              filter(
                count(r.id),
                fragment(
                  "jsonb_array_length(coalesce(?->'excluded', '[]'::jsonb)) > 0",
                  r.routing_decision
                )
              )
          }
      )

    %{
      requests: counts.requests,
      since: since,
      named_by: grouped(rows, "?->>'resolved_via'"),
      excluded: %{requests: counts.excluded, reasons: exclusions(rows)},
      strategy: %{
        ranked: counts.ranked,
        enforced: counts.enforced,
        decided: counts.decided,
        declined: counts.declined,
        fell_back: fell_back(rows),
        agreed: counts.agreed
      },
      floor_reinstated: counts.floor,
      pinned: counts.pinned,
      failover: counts.failover,
      dispatched: dispatched(rows),
      enforced: since |> Routing.enforced_outcomes([intent]) |> List.first()
    }
  end

  @doc """
  What a Task intent profile's classification recorded over the window
  starting at `since`: every decision Task intent ranked (`decisions`), by
  mode (`shadow`, `enforce`); per recorded task label, the requests that
  took its lane (no fallback) and the sources that named it (`header`,
  `agent`, `judge`, `carried`, `blocking`); and the requests that fell back
  to declared order, by reason (`targets_unavailable` among them: a known
  task whose models were all filtered out).

  A decision another strategy made under the same profile name is not one
  of these. `decisions: 0` means nothing was recorded, which a reader shows
  as no data, never as zero requests per lane. One grouped read: the
  window's `requested_at` range on its index, as `profile/2` reads, with
  groups bounded by the labels Task intent records (only defined tasks),
  its five sources, its closed fallback vocabulary and two modes.
  """
  @spec tasks(intent :: String.t(), since :: DateTime.t() | nil) :: tasks()
  def tasks(intent, since \\ nil) when is_binary(intent) do
    since = since || default_since()

    groups =
      Repo.all(
        from r in scoped(intent, since),
          where:
            fragment("?->'strategy'->'replay'->>'strategy'", r.routing_decision) ==
              "task_intent",
          group_by: [
            fragment("?->'strategy'->>'mode'", r.routing_decision),
            fragment("?->'strategy'->'replay'->'feature_values'->>'label'", r.routing_decision),
            fragment("?->'strategy'->'replay'->'feature_values'->>'source'", r.routing_decision),
            fragment("?->'strategy'->'replay'->>'fallback'", r.routing_decision)
          ],
          select: %{
            mode: fragment("?->'strategy'->>'mode'", r.routing_decision),
            label:
              fragment("?->'strategy'->'replay'->'feature_values'->>'label'", r.routing_decision),
            source:
              fragment("?->'strategy'->'replay'->'feature_values'->>'source'", r.routing_decision),
            fallback: fragment("?->'strategy'->'replay'->>'fallback'", r.routing_decision),
            count: count(r.id)
          }
      )

    {lanes, fell_back} = Enum.split_with(groups, &(is_nil(&1.fallback) and is_binary(&1.label)))

    %{
      since: since,
      decisions: Enum.sum_by(groups, & &1.count),
      modes: totals(groups, &(&1.mode || "unrecorded")),
      lanes:
        lanes
        |> Enum.group_by(& &1.label)
        |> Map.new(fn {label, rows} ->
          {label,
           %{
             requests: Enum.sum_by(rows, & &1.count),
             sources: rows |> totals(&(&1.source || "unrecorded")) |> sorted()
           }}
        end),
      fell_back: Enum.sum_by(fell_back, & &1.count),
      fallbacks: fell_back |> totals(&(&1.fallback || "no_label")) |> sorted()
    }
  end

  defp totals(rows, key) do
    Enum.reduce(rows, %{}, fn row, acc ->
      Map.update(acc, key.(row), row.count, &(&1 + row.count))
    end)
  end

  @doc """
  Whether a profile's window shows an Enforced strategy deciding under half
  of its requests: `Ixway.Observe.Routing.declines_most?/1` over the
  summary's `enforced` outcome, the rule Setup flags on too.
  """
  @spec declining?(summary() | nil) :: boolean()
  def declining?(%{enforced: outcome}), do: Routing.declines_most?(outcome)
  def declining?(_none), do: false

  defp scoped(intent, since) do
    from r in "gateway_requests",
      where: r.requested_at >= ^since,
      where: fragment("?->>'intent'", r.routing_decision) == ^intent
  end

  defp grouped(rows, "?->>'resolved_via'") do
    Repo.all(
      from r in rows,
        group_by: fragment("?->>'resolved_via'", r.routing_decision),
        select:
          {fragment("coalesce(?->>'resolved_via', 'unrecorded')", r.routing_decision),
           count(r.id)}
    )
    |> sorted()
  end

  defp fell_back(rows) do
    Repo.all(
      from r in rows,
        where: not is_nil(fragment("?->'strategy'->'replay'->>'fallback'", r.routing_decision)),
        where: fragment("?->'strategy'->'replay'->>'fallback'", r.routing_decision) != "declined",
        group_by: fragment("?->'strategy'->'replay'->>'fallback'", r.routing_decision),
        select:
          {fragment("?->'strategy'->'replay'->>'fallback'", r.routing_decision), count(r.id)}
    )
    |> sorted()
  end

  defp exclusions(rows) do
    Repo.all(
      from r in rows,
        cross_join:
          e in fragment(
            "jsonb_array_elements(coalesce(?->'excluded', '[]'::jsonb))",
            r.routing_decision
          ),
        group_by: fragment("?->>'reason'", e),
        select: {fragment("coalesce(?->>'reason', 'other')", e), count()}
    )
    |> sorted()
  end

  defp dispatched(rows) do
    Repo.all(
      from r in rows,
        where: not is_nil(fragment("?->'selected'->>'backend'", r.routing_decision)),
        group_by: [
          fragment("?->'selected'->>'backend'", r.routing_decision),
          fragment("?->'selected'->>'model'", r.routing_decision)
        ],
        select: {
          fragment("?->'selected'->>'backend'", r.routing_decision),
          fragment("?->'selected'->>'model'", r.routing_decision),
          count(r.id)
        }
    )
    |> Enum.map(fn {backend, model, n} -> {%{"backend" => backend, "model" => model}, n} end)
    |> sorted()
  end

  defp sorted(pairs), do: Enum.sort_by(pairs, fn {label, n} -> {-n, inspect(label)} end)
end
