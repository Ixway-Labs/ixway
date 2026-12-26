defmodule Ixway.Gateway.StoredResponses do
  @moduledoc """
  Which project created each stored Responses object this node knows about.

  Projects that share a provider credential share the provider's store, so
  the provider would let one continue another's response. The gateway refuses
  that from this record: a response id or output item id, the project whose
  request created it, and when. No prompt or reply text is held.

  A reply is recorded when Ixway relayed it natively, with a credential
  Ixway holds (`records?/1`), and neither the request nor the reply says
  `store: false`. The response id is written when the relay ends, however it
  ended; item ids follow from settlement. `Ixway.Observe.StoredResponseLoader`
  fills the table at boot and brings in what other nodes served. Nothing here
  reads a database.

  The record is a safeguard with limits, not a complete registry. An id it
  does not hold is unknown, and an unknown id passes. The oldest ids leave
  first, once there are more than `max_ids` or they are older than
  `window_days`. When two projects report one id, the earlier request keeps
  it, so an id cannot be claimed after the fact.
  """

  use GenServer

  alias Ixway.Dialect.Responses
  alias Ixway.Execution.Project
  alias Ixway.Gateway.Backend

  @table :ixway_gateway_stored_responses
  @trim_marker :trim_requested
  @trim_to 0.9
  @sweep_ms :timer.minutes(5)

  # Ids are bounded as the ledger bounds them. A longer one is never recorded.
  @max_id_bytes 255

  @typedoc "A project id as sixteen raw bytes, as Postgres returns it."
  @type owner :: <<_::128>>

  @doc "Starts the process that owns the table and keeps it within its bounds."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The configured bounds: how many ids are held, and for how many days."
  @spec limits() :: %{max_ids: pos_integer(), window_days: pos_integer()}
  def limits do
    config = Application.get_env(:ixway, __MODULE__, [])

    %{
      max_ids: Keyword.get(config, :max_ids, 200_000),
      window_days: Keyword.get(config, :window_days, 30)
    }
  end

  @doc """
  The project that owns what this key's requests create.

  A key always has a project: one issued without naming a project belongs to
  the default project, as its ledger rows do. Rotation keeps the project.
  """
  @spec owner(key :: %{optional(atom()) => term(), project_id: String.t() | nil}) :: owner()
  def owner(%{project_id: project_id}),
    do: Ecto.UUID.dump!(project_id || Project.default_id())

  @doc """
  Whether replies from this backend are recorded: it is reached with a
  credential Ixway holds, and it is not a Codex pool, which stores nothing.
  """
  @spec records?(backend :: Backend.t()) :: boolean()
  def records?(%Backend{auth: auth, credentials: []}) when auth in [:none, :client_passthrough],
    do: false

  def records?(%Backend{} = backend),
    do: Backend.req_llm_provider(backend) != {:ok, :openai_codex}

  @doc "Records ids as created by a project's request at `at`."
  @spec put(ids :: [String.t()], owner :: owner(), at :: DateTime.t()) :: :ok
  def put(ids, owner, %DateTime{} = at) do
    at = DateTime.to_unix(at, :microsecond)

    for id <- ids, is_binary(id), byte_size(id) in 1..@max_id_bytes, do: claim(id, owner, at)

    if :ets.info(@table, :size) > limits().max_ids, do: request_trim()
    :ok
  rescue
    # The owner is restarting, and the loader restarts with it.
    ArgumentError -> :ok
  end

  # Copied, so the table never keeps a whole response body alive through a
  # sub-binary. Two racing writers of one id both name its true creator.
  defp claim(id, owner, at) do
    case :ets.lookup(@table, id) do
      [{_id, _owner, recorded}] when recorded <= at -> true
      _absent_or_later -> :ets.insert(@table, {:binary.copy(id), :binary.copy(owner), at})
    end
  end

  # At most one trim is queued however many writers find the table full.
  defp request_trim do
    if :ets.insert_new(@table, {@trim_marker}), do: send(__MODULE__, :trim)
  end

  @doc """
  The first reference known to belong to another project, or nil.

  An id with whitespace around it is also looked up without, in case the
  provider ignores it. The reference comes back with the id as the record
  holds it, so it has no padding and is no longer than a recorded id can be.
  """
  @spec foreign(references :: [Responses.stored_reference()], owner :: owner()) ::
          Responses.stored_reference() | nil
  def foreign(references, owner) do
    Enum.find_value(references, fn {kind, id} ->
      trimmed = String.trim(id)

      cond do
        foreign_id?(id, owner) -> {kind, id}
        trimmed != id and foreign_id?(trimmed, owner) -> {kind, trimmed}
        true -> nil
      end
    end)
  rescue
    ArgumentError -> nil
  end

  defp foreign_id?(id, owner) do
    case :ets.lookup(@table, id) do
      [{_id, recorded, _at}] -> recorded != owner
      [] -> false
    end
  end

  @doc "How many ids are held."
  @spec size() :: non_neg_integer()
  def size, do: :ets.select_count(@table, [{{:_, :_, :_}, [], [true]}])

  @doc "Forgets every id on this node."
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, %{}}
  end

  @impl true
  def handle_info(:trim, state) do
    :ets.delete(@table, @trim_marker)
    trim(limits().max_ids)
    {:noreply, state}
  end

  def handle_info(:sweep, state) do
    cutoff = DateTime.add(DateTime.utc_now(), -limits().window_days, :day)
    delete_before(DateTime.to_unix(cutoff, :microsecond))
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  # Down to nine tenths, so a full table is trimmed once in a while and not on
  # every request.
  defp trim(max_ids) do
    if :ets.info(@table, :size) > max_ids do
      times = :ets.select(@table, [{{:_, :_, :"$1"}, [], [:"$1"]}])
      keep = max(trunc(max_ids * @trim_to), 1)
      times |> Enum.sort(:desc) |> Enum.at(keep - 1) |> delete_before()
    end
  end

  defp delete_before(cutoff),
    do: :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", cutoff}], [true]}])
end
