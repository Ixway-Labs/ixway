defmodule Ixway.Commands do
  @moduledoc """
  Transactional current-authority checks with publication after commit.

  The authority advisory lock belongs to the transaction, including nested
  context commands, so this works behind transaction-mode PostgreSQL poolers.
  Contexts use `after_commit/1` for cache writes and notifications. A command's
  queued publications are discarded on rollback, exceptions or process exit.
  Outside a command wrapper, a context that already committed publishes normally.
  An unmanaged surrounding transaction suppresses publication; callers that
  need publication must use this wrapper or explicitly publish after committing.
  """
  alias Ixway.{Access, Repo}
  @publications_key {__MODULE__, :publications}
  @responses_key {__MODULE__, :responses}
  @completed_key {__MODULE__, :completed_response}
  @correlation_key {__MODULE__, :correlation_id}
  @doc "Returns the current command's audit correlation ID, or nil outside its transaction lifecycle."
  @spec correlation_id() :: Ecto.UUID.t() | nil
  def correlation_id, do: Process.get(@correlation_key)

  @origin_key {__MODULE__, :origin}

  @typedoc """
  A change's origin beyond its actor: the control-MCP plan that applied it,
  and, when the approval page supplies it, this gateway's public URL.
  """
  @type origin :: %{
          required(:plan_id) => Ecto.UUID.t(),
          required(:token_id) => Ecto.UUID.t(),
          optional(:public_url) => String.t()
        }

  @doc """
  Runs `fun` with every change it records attributed to `origin`.

  Change-log writers read `plan_id/0`, so a plan's writes link to it through
  the same context functions that pages call (ADR-0281 decision 5).
  """
  @spec with_origin(origin :: origin(), fun :: (-> result)) :: result when result: term()
  def with_origin(%{plan_id: _, token_id: _} = origin, fun) when is_function(fun, 0) do
    previous = Process.get(@origin_key)
    Process.put(@origin_key, origin)

    try do
      fun.()
    after
      if previous,
        do: Process.put(@origin_key, previous),
        else: Process.delete(@origin_key)
    end
  end

  @doc "The origin of the running change, or nil for a page, API or task change."
  @spec origin() :: origin() | nil
  def origin, do: Process.get(@origin_key)

  @doc "The plan applying the running change, or nil."
  @spec plan_id() :: Ecto.UUID.t() | nil
  def plan_id, do: get_in(Process.get(@origin_key) || %{}, [:plan_id])

  @doc "Whether checked mutations are enabled in this runtime. Local showcase serving freezes them."
  @spec writable?() :: boolean()
  def writable?, do: not match?(%{read_only: true}, Application.get_env(:ixway, :demo_runtime))

  @doc "Run a command under the current policy, keeping callbacks' return values."
  @spec run(
          caller :: Ixway.Accounts.Scope.t() | nil,
          permitted :: (Ixway.Accounts.Scope.t() -> boolean()),
          command :: (-> result),
          refused :: (-> denial),
          metadata :: map()
        ) :: result | denial
        when result: var, denial: var
  def run(caller, permitted, command, refused, metadata \\ %{}) do
    {_status, response} = run_with_status(caller, permitted, command, refused, metadata)
    response
  end

  @doc "Return a committed response separately from a rolled-back or unmanaged response."
  @spec run_committed(
          caller :: Ixway.Accounts.Scope.t() | nil,
          permitted :: (Ixway.Accounts.Scope.t() -> boolean()),
          command :: (-> result),
          refused :: (-> denial),
          metadata :: map()
        ) :: {:ok, result | denial} | {:error, result | denial}
        when result: var, denial: var
  def run_committed(caller, permitted, command, refused, metadata \\ %{}) do
    case run_with_status(caller, permitted, command, refused, metadata) do
      {:committed, response} -> {:ok, response}
      {_status, response} -> {:error, response}
    end
  end

  defp run_with_status(caller, permitted, command, refused, metadata) do
    if Process.get(@publications_key) do
      {:uncommitted, checked(caller, permitted, command, refused, metadata)}
    else
      surrounding_transaction? = Repo.in_transaction?()
      Process.put(@publications_key, [])
      Process.put(@responses_key, [])
      Process.delete(@completed_key)
      Process.put(@correlation_key, Ecto.UUID.generate())

      try do
        result =
          Repo.transact(fn ->
            Access.lock!()
            response = checked(caller, permitted, command, refused, metadata)
            Process.put(@completed_key, {:completed, response})
            {:ok, response}
          end)

        publications = Process.get(@publications_key)
        responses = Process.get(@responses_key)
        completed = Process.get(@completed_key)
        Process.delete(@publications_key)
        Process.delete(@responses_key)
        Process.delete(@completed_key)

        unless surrounding_transaction?, do: responses |> Enum.reverse() |> Enum.each(& &1.())

        case result do
          {:ok, value} ->
            unless surrounding_transaction?,
              do: publications |> Enum.reverse() |> Enum.each(& &1.())

            {if(surrounding_transaction?, do: :uncommitted, else: :committed), value}

          {:error, _} ->
            audit(caller, :failed, Map.put(metadata, :reason, "transaction rolled back"))
            {:rolled_back, rollback_response(completed, refused)}
        end
      catch
        :error, reason ->
          stack = __STACKTRACE__
          record_exception(caller, metadata, surrounding_transaction?)
          :erlang.raise(:error, reason, stack)
      after
        Process.delete(@publications_key)
        Process.delete(@responses_key)
        Process.delete(@completed_key)
        Process.delete(@correlation_key)
      end
    end
  end

  defp record_exception(_caller, _metadata, true), do: :ok

  defp record_exception(caller, metadata, false) do
    Process.delete(@publications_key)
    responses = Process.delete(@responses_key) || []
    Enum.each(Enum.reverse(responses), & &1.())
    audit(caller, :failed, Map.put(metadata, :reason, "exception"))
  end

  # Nested context transactions mark the enclosing transaction for rollback.
  # Preserve the callback's validation response after that rollback, while its
  # writes and queued publications are still discarded. Explicit rollback before
  # a callback produces a response continues to use the refusal callback.
  defp rollback_response({:completed, response}, _refused), do: response
  defp rollback_response(nil, refused), do: refused.()

  @doc "Capture a trusted initiating identity for delayed work, without credentials or assurance timestamps."
  @spec actor(scope :: Ixway.Accounts.Scope.t() | nil) ::
          %{String.t() => String.t() | integer() | nil} | nil
  def actor(scope) do
    case Access.current(scope) do
      nil ->
        nil

      current ->
        %{
          "authority_actor_type" => to_string(current.actor_type),
          "authority_actor_id" => current.actor_id,
          "authority_session_id" => current.auth_session_id,
          "authority_access_version" => current.access_version
        }
    end
  end

  @doc "Reconstruct current delayed-work authority from its persisted identity and source session."
  @spec actor_scope(identity :: map() | nil) :: Ixway.Accounts.Scope.t() | nil
  def actor_scope(%{
        "authority_actor_type" => "human",
        "authority_actor_id" => id,
        "authority_session_id" => session
      })
      when is_binary(id) and is_binary(session),
      do: Access.scope(%{id: id, auth_session_id: session})

  def actor_scope(%{
        "authority_actor_type" => "service",
        "authority_actor_id" => id,
        "authority_access_version" => revision
      })
      when is_binary(id) and is_integer(revision),
      do:
        Access.current(%Ixway.Accounts.Scope{
          actor_type: :service,
          actor_id: id,
          access_version: revision
        })

  def actor_scope(_), do: nil

  @doc "Persist denial/attempt outcomes after a managed command finishes, even when it rolls back."
  @spec after_response(fun :: (-> result)) :: :ok | result when result: var
  def after_response(fun) when is_function(fun, 0) do
    case Process.get(@responses_key) do
      nil ->
        if Repo.in_transaction?(), do: :ok, else: fun.()

      queued ->
        Process.put(@responses_key, [fun | queued])
        :ok
    end
  end

  @doc "Defer a context's publication until the enclosing checked command commits."
  @spec after_commit(fun :: (-> result)) :: :ok | result when result: var
  def after_commit(fun) when is_function(fun, 0) do
    case Process.get(@publications_key) do
      nil ->
        if Repo.in_transaction?(), do: :ok, else: fun.()

      queued ->
        Process.put(@publications_key, [fun | queued])
        :ok
    end
  end

  defp checked(caller, permitted, command, refused, metadata) do
    current = Access.current(caller)

    if (writable?() and current) && permitted.(current) do
      audit_now!(current, :authorized, metadata)
      # Insert the transaction receipt before the callback: a nested rollback
      # may leave the connection unusable. Both rows only become visible if
      # this enclosing transaction actually commits.
      audit_now!(current, :transaction_committed, metadata)
      command.()
    else
      audit(caller, :denied, metadata)
      refused.()
    end
  end

  defp audit(caller, outcome, metadata) do
    metadata = Map.put_new(metadata, :correlation_id, correlation_id())

    metadata =
      if caller, do: Map.put_new(metadata, :version, caller.access_version), else: metadata

    after_response(fn ->
      {:ok, _} =
        Access.audit(
          caller,
          Map.get(metadata, :action, :checked_command),
          Map.get(metadata, :resource),
          outcome,
          Map.take(metadata, [:project_id, :reason, :correlation_id, :version])
        )

      :ok
    end)
  end

  defp audit_now!(caller, outcome, metadata) do
    {:ok, _} =
      Access.audit(
        caller,
        Map.get(metadata, :action, :checked_command),
        Map.get(metadata, :resource),
        outcome,
        metadata
      )

    :ok
  end
end
