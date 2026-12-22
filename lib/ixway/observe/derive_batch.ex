defmodule Ixway.Observe.DeriveBatch do
  @moduledoc """
  Packs already-settled turns into bounded Oban jobs within one Writer batch.

  The project and virtual key delimit the group. The asserted session only
  orders work within that scope. Every member still resolves its own parent,
  runs the normal Derive worker and commits independently.

  A snoozed turn gets a durable individual retry and its siblings can finish.
  When Oban retries an interrupted batch, all members get individual jobs so
  a recurring failure cannot keep the remaining turns behind it.
  """

  use Oban.Worker, queue: :derive, max_attempts: 5

  import Ecto.Query

  alias Ixway.Metrics
  alias Ixway.Observe.{Derive, DerivePressure, Envelope, Settlement}
  alias Ixway.Repo

  @max_size 4
  @max_member_bytes 16 * 1_024

  @doc "Returns the member IDs of a standalone or grouped Derive job."
  @spec members(job :: map()) :: [binary()]
  def members(%{worker: "Ixway.Observe.Derive", args: %{"request_id" => id}}) when is_binary(id),
    do: [id]

  def members(%{worker: "Ixway.Observe.DeriveBatch", args: %{"requests" => ids}})
      when is_list(ids) and length(ids) in 2..@max_size do
    if Enum.all?(ids, &is_binary/1), do: ids, else: []
  end

  def members(_job), do: []

  @doc "Enqueues the Writer's ready rows using the deployment's configured batch size."
  @spec enqueue(rows :: [{Settlement.t(), map()}]) :: :ok
  def enqueue([]), do: :ok

  def enqueue(rows) do
    mode = Application.get_env(:ixway, __MODULE__, 1)
    size = if mode == :auto, do: automatic_size(), else: mode

    if size == 1 do
      Derive.enqueue_all(for({_settlement, row} <- rows, do: row.id), :settlement)
      record_schedule(mode, length(rows), length(rows))
    else
      jobs = rows |> groups(size) |> Enum.map(&changeset/1) |> Oban.insert_all()
      record_schedule(mode, length(rows), length(jobs))
    end

    :ok
  end

  defp automatic_size do
    if DerivePressure.active?(), do: @max_size, else: 1
  end

  defp record_schedule(mode, requests, jobs) do
    label = if mode == :auto, do: "auto", else: "fixed"
    Metrics.inc("ixway_derive_enqueued_total", [mode: label, unit: "turn"], requests)
    Metrics.inc("ixway_derive_enqueued_total", [mode: label, unit: "job"], jobs)
  end

  @doc false
  @spec groups(rows :: [{Settlement.t(), map()}], size :: 2..4) :: [[binary()]]
  def groups(rows, size) when size in 2..@max_size do
    rows
    |> Enum.with_index()
    |> Enum.group_by(fn {entry, _index} -> group_key(entry) end)
    |> Enum.flat_map(fn {_key, ready} ->
      ready
      |> Enum.sort_by(fn {{_settlement, row}, _index} -> row.requested_at end, DateTime)
      |> Enum.chunk_every(size)
      |> Enum.map(fn members ->
        position = members |> Enum.map(&elem(&1, 1)) |> Enum.min()
        {position, Enum.map(members, fn {{_settlement, row}, _index} -> row.id end)}
      end)
    end)
    |> Enum.sort()
    |> Enum.map(&elem(&1, 1))
  end

  # Bound the bytes admitted to one job using the Writer's protected
  # envelopes, including when raw capture is disabled. Large histories
  # increased findings lag when packed into groups in gateway qualification.
  defp group_key(
         {%Settlement{envelope: %Envelope{request_body: request, response_body: response}},
          %{
            project_id: <<_::128>> = project,
            virtual_key_id: <<_::128>> = key,
            session_id: <<_, _::binary>> = session,
            session_source: source,
            in_thread: true,
            interrupted: false,
            request_body_shed: false
          }}
       )
       when source in ["client_header", "metadata"] and is_binary(request) and
              is_binary(response) and
              byte_size(request) + byte_size(response) <= @max_member_bytes,
       do: {project, key, source, session}

  defp group_key({_settlement, %{id: id}}), do: id

  defp changeset([id]), do: Derive.settlement_job(id)

  defp changeset(ids), do: new(%{"requests" => Enum.map(ids, &Ecto.UUID.load!/1)})

  @impl Oban.Worker
  def perform(%Oban.Job{id: id, attempt: attempt, args: %{"requests" => requests}})
      when is_list(requests) and length(requests) in 2..@max_size do
    if attempt == 1 do
      requests
      |> Enum.flat_map(&derive_or_delay/1)
      |> handoff(id)
    else
      requests
      |> Enum.map(&{&1, 0})
      |> handoff(id)
    end
  end

  defp derive_or_delay(id) do
    case Derive.perform(%Oban.Job{args: %{"request_id" => id, "source" => "settlement"}}) do
      :ok -> []
      {:snooze, seconds} -> [{id, seconds}]
    end
  end

  defp handoff([], _batch), do: :ok

  defp handoff(turns, batch) do
    # The acknowledgement follows commit. The origin key makes a second
    # attempt safe when the first committed its inserts and lost its ack.
    case Repo.transaction(fn -> Enum.each(turns, &insert_retry(&1, batch)) end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp insert_retry({id, seconds}, batch) do
    job =
      Derive.new(%{"request_id" => id, "source" => "settlement", "derive_batch_id" => batch},
        schedule_in: seconds,
        unique: [keys: [:request_id, :derive_batch_id], period: :infinity, states: :all]
      )

    case Oban.insert(job) do
      {:ok, %Oban.Job{conflict?: false}} -> :ok
      {:ok, %Oban.Job{conflict?: true}} -> confirm_retry(id, batch)
      {:error, _changeset} -> Repo.rollback(:handoff_rejected)
    end
  end

  # Basic can report a uniqueness conflict on lock contention before any
  # matching job is committed. A conflict alone cannot acknowledge a turn.
  defp confirm_retry(id, batch) do
    origin = %{"request_id" => id, "derive_batch_id" => batch}

    if Repo.exists?(
         from job in Oban.Job,
           where:
             job.queue == "derive" and job.worker == "Ixway.Observe.Derive" and
               fragment("? @> ?", job.args, type(^origin, :map))
       ) do
      :ok
    else
      Repo.rollback(:handoff_locked)
    end
  end
end
