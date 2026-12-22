defmodule Ixway.Observe.CapturePartitions do
  @moduledoc """
  The day partitions of `raw_captures` (ADR-0146).

  Captures are the one store retention boxes by time, and with a
  partition per day the purge drops a day of bodies at once, where a batched
  delete cleared at most a few million rows in its ten-minute budget.

  The partitioning is by the day a capture was written, `inserted_at`. A
  capture is written at or after the request it records, so a partition whose
  days all end before the retention cutoff holds only captures of requests
  made before it, and `drop_before/1` drops it whole. What remains past the
  cutoff — a capture written late, or one in the default partition — goes a
  row at a time as before.

  ## A write never waits on this module

  A default partition takes any capture no day partition covers, so a
  missing partition costs a later move, never a lost capture. `ensure/2`
  creates the days ahead and, for a day it creates, moves that day's rows out
  of the default partition first, because Postgres refuses to attach a range
  the default partition already holds rows for. It runs in the daily
  retention sweep, and the migration that partitioned the table created the
  first week.

  Names are `raw_captures_pYYYYMMDD`. The history partition,
  `raw_captures_history`, is the table as it stood before, bounded by the
  day after the migration ran.
  """

  alias Ixway.Repo

  @days_ahead 7

  # The only partitions retention drops: a day's, or the history the
  # migration attached. Anything else attached to the table is not ours to
  # drop, and its name is never interpolated into DDL.
  @droppable ~r/\Araw_captures_(p\d{8}|history)\z/
  @parent "raw_captures"
  @default "raw_captures_default"

  @typedoc "A partition and the half-open range of `inserted_at` it holds."
  @type partition :: %{
          name: String.t(),
          from: NaiveDateTime.t() | nil,
          to: NaiveDateTime.t() | nil
        }

  @doc """
  Creates the day partitions from `from` for `days` days that do not exist,
  moving each one's rows out of the default partition. Returns the days
  created.
  """
  @spec ensure(from :: Date.t(), days :: pos_integer()) :: [Date.t()]
  def ensure(from \\ Date.utc_today(), days \\ @days_ahead) do
    ranges = Enum.reject(partitions(), &is_nil(&1.to))

    for day <- Date.range(from, Date.add(from, days - 1)),
        not covered?(ranges, day) do
      create(day)
      day
    end
  end

  @doc """
  Drops every partition all of whose captures were written before `before`,
  and returns how many captures went with them. The default partition is
  never dropped.
  """
  @spec drop_before(before :: DateTime.t()) :: non_neg_integer()
  def drop_before(%DateTime{} = before) do
    cutoff = DateTime.to_naive(before)

    partitions()
    |> Enum.filter(&droppable?(&1, cutoff))
    |> Enum.map(&drop/1)
    |> Enum.sum()
  end

  defp droppable?(%{to: nil}, _cutoff), do: false

  defp droppable?(%{to: to, name: name}, cutoff),
    do: NaiveDateTime.compare(to, cutoff) != :gt and Regex.match?(@droppable, name)

  @doc "The partitions of `raw_captures`, with their bounds; nil for the default's."
  @spec partitions() :: [partition()]
  def partitions do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT c.relname, pg_get_expr(c.relpartbound, c.oid)
        FROM pg_inherits i
        JOIN pg_class c ON c.oid = i.inhrelid
        WHERE i.inhparent = $1::text::regclass
        ORDER BY c.relname
        """,
        [@parent]
      )

    for [name, bound] <- rows,
        do: %{name: name, from: bound_at(bound, "FROM"), to: bound_at(bound, "TO")}
  end

  defp bound_at(bound, side) do
    case Regex.run(~r/#{side} \('([^']+)'\)/, bound) do
      [_match, value] -> NaiveDateTime.from_iso8601!(value)
      nil -> nil
    end
  end

  defp covered?(ranges, day) do
    start = NaiveDateTime.new!(day, ~T[00:00:00])

    Enum.any?(ranges, fn %{from: from, to: to} ->
      (is_nil(from) or NaiveDateTime.compare(from, start) != :gt) and
        NaiveDateTime.compare(to, start) == :gt
    end)
  end

  # Built standalone and attached, so the rows the default partition already
  # holds for the day can be moved in first: Postgres checks the default
  # partition holds none of the new range before it attaches one.
  #
  # The table name is interpolated because DDL takes no parameters; it is
  # built from a `Date`, never from input.
  # sobelow_skip ["SQL.Query"]
  defp create(day) do
    name = "raw_captures_p" <> Calendar.strftime(day, "%Y%m%d")
    from = NaiveDateTime.new!(day, ~T[00:00:00])
    to = NaiveDateTime.new!(Date.add(day, 1), ~T[00:00:00])

    {:ok, _} =
      Repo.transaction(fn ->
        # A capture landing in the default partition for this day between the
        # move and the attach would fail the attach: hold off writes into it.
        Repo.query!("LOCK TABLE #{@default} IN SHARE ROW EXCLUSIVE MODE")
        Repo.query!("CREATE TABLE #{name} (LIKE #{@parent} INCLUDING ALL)")

        Repo.query!(
          """
          WITH moved AS (
            DELETE FROM #{@default} WHERE inserted_at >= $1 AND inserted_at < $2 RETURNING *
          )
          INSERT INTO #{name} SELECT * FROM moved
          """,
          [from, to]
        )

        Repo.query!("""
        ALTER TABLE #{@parent} ATTACH PARTITION #{name}
          FOR VALUES FROM ('#{NaiveDateTime.to_iso8601(from)}') TO ('#{NaiveDateTime.to_iso8601(to)}')
        """)
      end)

    :ok
  end

  # The name matched `@droppable` above; DDL takes no parameters.
  # sobelow_skip ["SQL.Query"]
  defp drop(%{name: name}) do
    %{rows: [[count]]} = Repo.query!("SELECT count(*) FROM #{name}")

    {:ok, _} =
      Repo.transaction(fn ->
        Repo.query!("ALTER TABLE #{@parent} DETACH PARTITION #{name}")
        Repo.query!("DROP TABLE #{name}")
      end)

    count
  end
end
