defmodule Ixway.CloudAgents do
  @moduledoc """
  Standalone, owner-bound Cloud Agents pilot. One connection, one approved
  repository and one outstanding run. All writes live on the control plane.
  """

  import Ecto.Query, only: [from: 2]
  alias Ixway.{Access, Commands, ManagedPolicy, Repo}
  alias Ixway.Accounts.{Scope, User, UserToken}
  alias Ixway.Batches.Cipher
  alias Ixway.CloudAgents.{Client, Connection, Run, SendFence, Worker}
  alias Ixway.Execution.Project
  alias Ixway.Security.Keyring

  @connection "00000000-0000-0000-0000-000000000001"
  @terminal ~w(finished failed cancelled expired refused)
  @repo ~r/\Ahttps:\/\/github\.com\/[A-Za-z0-9-]+\/[A-Za-z0-9_.-]+\z/
  @sha ~r/\A[0-9a-f]{40}\z/
  @model ~r/\A[A-Za-z0-9_.-]{1,100}\z/

  @doc "Checks whether the run has reached a final local state."
  @spec terminal?(state :: String.t()) :: boolean()
  def terminal?(state), do: state in @terminal

  @doc "Checks for a human owner on a writable standalone installation."
  @spec available?(scope :: Scope.t() | nil) :: boolean()
  def available?(scope), do: owner?(scope)

  @doc "Returns IDs of projects the current owner can configure."
  @spec projects(scope :: Scope.t() | nil) :: [Ecto.UUID.t()]
  def projects(scope) do
    if owner?(scope), do: Access.projects(scope, :project_configure), else: []
  end

  @doc "Fetches the owner’s connection summary and up to twenty recent runs without prompts or credentials."
  @spec view(scope :: Scope.t() | nil) :: {:ok, map() | nil, [map()]} | {:error, :forbidden}
  def view(scope) do
    if owner?(scope),
      do: view_connection(scope, Repo.get(Connection, @connection)),
      else: {:error, :forbidden}
  end

  defp view_connection(_scope, nil), do: {:ok, nil, []}

  defp view_connection(scope, %Connection{owner_id: owner, project_id: project} = connection) do
    case authorize(scope, project) do
      {:ok, %Scope{actor_id: ^owner}} ->
        runs =
          Repo.all(
            from r in Run,
              where: r.connection_id == ^@connection,
              order_by: [desc: r.inserted_at],
              limit: 20,
              select:
                map(r, [
                  :id,
                  :state,
                  :run_id,
                  :remote_status,
                  :reason,
                  :usage,
                  :cancel_requested_at,
                  :inserted_at
                ])
          )

        details = Map.take(connection, [:project_id, :repository, :starting_ref, :model])
        {:ok, Map.put(details, :connected, is_binary(connection.credential)), runs}

      _ ->
        {:error, :forbidden}
    end
  end

  @doc "Verifies the provider identity, repository and model before recording the owner’s connection."
  @spec configure(scope :: Scope.t(), attrs :: map()) :: {:ok, Ecto.UUID.t()} | {:error, atom()}
  def configure(scope, attrs) do
    with {:ok, config} <- configuration(attrs),
         {:ok, _} <- authorize(scope, config.project_id),
         :ok <- unconfigured(),
         :ok <- Keyring.require_key(),
         {:ok, user_id} <- Client.verify(config.credential, config.repository, config.model) do
      transaction(fn -> create_connection(scope, user_id, config) end)
    end
  end

  defp create_connection(scope, user_id, config) do
    with {:ok, owner} <- authorize(scope, config.project_id),
         :ok <- unconfigured() do
      attrs = %{
        id: @connection,
        owner_id: owner.actor_id,
        provider_user_id: user_id,
        credential: seal_credential(config.credential)
      }

      connection = %Connection{} |> struct!(Map.merge(config, attrs)) |> Repo.insert!(log: false)
      {:ok, _} = Access.audit(scope, "cloud_agent.connect", connection.id, :allowed)
      {:ok, connection.id}
    end
  end

  @doc "Replaces the credential only for the same provider identity and unchanged connection revision."
  @spec rotate(scope :: Scope.t(), credential :: String.t()) ::
          {:ok, Ecto.UUID.t()} | {:error, atom()}
  def rotate(scope, credential) do
    with {:ok, connection} <- owned_connection(scope),
         :ok <- validate_credential(credential),
         :ok <- Keyring.require_key(),
         {:ok, user_id} <- Client.verify(credential, connection.repository, connection.model) do
      transaction(fn -> rotate_connection(scope, user_id, credential, connection.revision) end)
    end
  end

  defp rotate_connection(scope, user_id, credential, revision) do
    case owned_connection(scope) do
      {:ok, %Connection{revision: ^revision, provider_user_id: ^user_id} = current} ->
        update(current, %{credential: seal_credential(credential), revision: revision + 1})
        {:ok, _} = Access.audit(scope, "cloud_agent.rotate", current.id, :allowed)
        {:ok, current.id}

      _ ->
        {:error, :connection_changed}
    end
  end

  @doc "Removes the connection credential and refuses pending runs before dispatch."
  @spec revoke(scope :: Scope.t()) :: {:ok, :revoked} | {:error, :forbidden}
  def revoke(scope) do
    transaction(fn ->
      with {:ok, connection} <- owned_connection(scope) do
        update(connection, %{credential: nil, revision: connection.revision + 1})
        now = DateTime.utc_now()

        Repo.update_all(
          from(r in Run, where: r.connection_id == ^@connection and r.state == "pending"),
          set: [
            state: "refused",
            reason: "credential_revoked",
            prompt: nil,
            session_id: nil,
            updated_at: now
          ]
        )

        Repo.update_all(
          from(r in Run, where: r.connection_id == ^@connection and r.state not in ^@terminal),
          set: [reason: "credential_revoked", updated_at: now]
        )

        {:ok, _} = Access.audit(scope, "cloud_agent.revoke", connection.id, :allowed)
        {:ok, :revoked}
      end
    end)
  end

  @doc "Enqueues an explicitly approved prompt once per run ID while the connection is available."
  @spec submit(scope :: Scope.t(), id :: Ecto.UUID.t(), attrs :: map()) ::
          {:ok, Ecto.UUID.t()} | {:error, atom()}
  def submit(scope, id, %{"prompt" => prompt, "approved" => approved})
      when is_binary(prompt) and byte_size(prompt) in 1..8_000 and approved in ["true", true] do
    with {:ok, id} <- Ecto.UUID.cast(id), :ok <- Keyring.require_key() do
      transaction(fn -> submit_run(scope, id, prompt) end)
    else
      :error -> {:error, :invalid_request}
      other -> other
    end
  end

  def submit(_, _, _), do: {:error, :invalid_request}

  defp submit_run(scope, id, prompt) do
    with {:ok, connection} <- owned_connection(scope) do
      insert_run(scope, connection, id, prompt)
    end
  end

  @doc "Cancels pending work locally or records a request to cancel an outstanding provider run."
  @spec cancel(scope :: Scope.t(), id :: Ecto.UUID.t()) ::
          {:ok, :terminal | :cancelled | :requested} | {:error, atom()}
  def cancel(scope, id) do
    transaction(fn ->
      with {:ok, run} <- owned_run(scope, id) do
        cancel_run(run)
      end
    end)
  end

  defp cancel_run(%Run{state: state}) when state in @terminal, do: {:ok, :terminal}

  defp cancel_run(%Run{state: "pending"} = run) do
    update(run, %{state: "cancelled", prompt: nil, session_id: nil})
    {:ok, :cancelled}
  end

  defp cancel_run(run) do
    update(run, %{cancel_requested_at: run.cancel_requested_at || DateTime.utc_now()})
    enqueue(run.id)
    {:ok, :requested}
  end

  @doc "Schedules another status check for a run owned by the caller."
  @spec refresh(scope :: Scope.t(), id :: Ecto.UUID.t()) :: {:ok, :requested} | {:error, atom()}
  def refresh(scope, id) do
    transaction(fn ->
      with {:ok, run} <- owned_run(scope, id) do
        enqueue(run.id)
        {:ok, :requested}
      end
    end)
  end

  @doc "Persists a new event cursor only if the connection revision and previous cursor still match."
  @spec progress(scope :: Scope.t(), id :: Ecto.UUID.t()) ::
          {:ok, String.t()} | {:error, :progress_unavailable}
  def progress(scope, id) do
    with {:ok, connection} <- owned_connection(scope),
         {:ok, %Run{run_id: run_id} = run} when is_binary(run_id) <- owned_run(scope, id),
         {:ok, key} <- Cipher.open(connection.credential, Connection.credential_context()),
         {:ok, %{cursor: _, status: _} = update} <-
           Client.progress(key, run.id, run_id, run.event_cursor) do
      transaction(fn -> save_progress(scope, run, connection.revision, update) end)
    else
      _ ->
        refresh(scope, id)
        {:error, :progress_unavailable}
    end
  end

  defp save_progress(scope, run, revision, progress) do
    with {:ok, %Connection{revision: ^revision}} <- owned_connection(scope),
         {:ok, current} <- owned_run(scope, run.id),
         true <- current.event_cursor == run.event_cursor do
      update(current, %{event_cursor: progress.cursor})
      {:ok, progress.status}
    else
      _ -> {:error, :progress_unavailable}
    end
  end

  @doc "Fetches terminal output after checking content access and checks it again before returning the result."
  @spec result(scope :: Scope.t(), id :: Ecto.UUID.t()) ::
          {:ok, String.t()} | {:error, :result_unavailable}
  def result(scope, id) do
    with {:ok, connection} <- owned_connection(scope),
         true <- Access.allowed?(scope, :content_read, connection.project_id),
         {:ok, %{id: id, run_id: run_id, state: state}}
         when is_binary(run_id) and state in @terminal <-
           owned_run(scope, id),
         {:ok, key} <- Cipher.open(connection.credential, Connection.credential_context()),
         {:ok, result} <- Client.result(key, id, run_id),
         {:ok, %{revision: revision}} when revision == connection.revision <-
           owned_connection(scope),
         true <- Access.allowed?(scope, :content_read, connection.project_id) do
      {:ok, result}
    else
      _ -> {:error, :result_unavailable}
    end
  end

  # Commit the create claim before any provider I/O. A restarted worker can
  # only reconcile that agent ID, even if the original response was lost.
  @doc false
  @spec next(id :: Ecto.UUID.t()) :: {:ok, :dispatch | :stop | {:observe, String.t(), Run.t()}}
  def next(id) do
    transaction(fn ->
      with true <- enabled?(),
           %Run{} = run <- Repo.get(Run, id),
           %Connection{} = connection <- Repo.get(Connection, run.connection_id) do
        action(run, connection)
      else
        _ -> {:ok, :stop}
      end
    end)
  end

  @doc false
  @spec dispatch(id :: Ecto.UUID.t()) :: {:ok, :stop | :observe}
  def dispatch(id) do
    case Repo.get(Run, id) do
      %Run{state: "submitting", prompt: prompt} = run when is_binary(prompt) ->
        result = prepare_create(run)
        transaction(fn -> finish_create(id, result) end)

      _ ->
        {:ok, :stop}
    end
  end

  defp prepare_create(run) do
    with true <- enabled?(),
         %Connection{revision: revision} = connection <- Repo.get(Connection, run.connection_id),
         true <- revision == run.connection_revision,
         {:ok, key} <- Cipher.open(connection.credential, Connection.credential_context()),
         {:ok, prompt} <- Cipher.open(run.prompt, Run.prompt_context(run.id)) do
      SendFence.run(
        fn -> Client.create(key, run.id, connection, prompt) end,
        fn permit -> authorize_create(run.id, revision, permit) end
      )
    else
      _ -> {:error, :authority_changed}
    end
  end

  # The synchronous transport has already connected and is suspended before
  # its write. Keep the authority fence through that short write only.
  defp authorize_create(id, revision, permit) do
    Repo.transact(
      fn ->
        with :ok <- authorize_transport(id, revision),
             proof_started = System.monotonic_time(:millisecond),
             true <- Access.shared_lock_held?() do
          permit.(proof_started)
        else
          false -> {:error, :local_transport}
          {:error, _} = error -> error
        end
      end,
      # SendFence's deadline expires before this checkout can time out.
      timeout: 10_000
    )
  end

  # An access change holding the exclusive authority lock for longer than
  # 500 ms refuses this dispatch terminally (`refused`, reason
  # `local_transport`): the run is not retried and its prompt is discarded,
  # so the user submits again. Deliberate, and kept on review: the
  # transport sits connected and parked before its write while this waits,
  # inside SendFence's eight-second deadline, so the wait stays short and a
  # refusal is never silently re-dispatched.
  defp authorize_transport(id, revision) do
    Repo.query!("SET LOCAL lock_timeout = '500ms'")
    Access.shared_lock!()

    with true <- enabled?(),
         %Run{state: "submitting", prompt: prompt, cancel_requested_at: nil} = run
         when is_binary(prompt) <- Repo.one(from r in Run, where: r.id == ^id, lock: "FOR UPDATE"),
         %Connection{revision: ^revision} = connection <- Repo.get(Connection, run.connection_id),
         true <- locked_authority?(connection, run.session_id),
         scope = Access.scope(%{id: connection.owner_id, auth_session_id: run.session_id}),
         {:ok, _} <- authorize(scope, connection.project_id) do
      update(run, %{prompt: nil, session_id: nil})
      :ok
    else
      %Run{cancel_requested_at: %DateTime{}} -> {:error, :cancelled}
      _ -> {:error, :authority_changed}
    end
  rescue
    error in Postgrex.Error ->
      case error.postgres do
        %{code: :lock_not_available} -> {:error, :local_transport}
        _ -> reraise error, __STACKTRACE__
      end
  end

  defp finish_create(id, result) do
    case Repo.get(Run, id) do
      %Run{state: "submitting"} = run -> record_create(run, result)
      _ -> {:ok, :stop}
    end
  end

  defp locked_authority?(connection, session_id) do
    lock_row(User, connection.owner_id) and lock_row(Project, connection.project_id) and
      (is_nil(session_id) or lock_row(UserToken, session_id))
  end

  defp lock_row(schema, id) do
    Repo.one(from row in schema, where: row.id == ^id, lock: "FOR SHARE", select: row.id) == id
  end

  defp record_create(run, {:ok, %{remote_status: status} = remote}) do
    update(run, Map.merge(remote, %{state: Run.state_for(status), prompt: nil, session_id: nil}))
    {:ok, :observe}
  end

  defp record_create(run, {:error, :cancelled}) do
    update(run, %{state: "cancelled", prompt: nil, session_id: nil})
    {:ok, :stop}
  end

  defp record_create(run, {:error, reason})
       when reason in [:refused, :authority_changed, :local_transport] do
    reason = if reason == :refused, do: "provider_refused", else: Atom.to_string(reason)
    update(run, %{state: "refused", reason: reason, prompt: nil, session_id: nil})
    {:ok, :stop}
  end

  defp record_create(run, _ambiguous) do
    update(run, %{state: "unknown", reason: "remote_unconfirmed", prompt: nil, session_id: nil})
    {:ok, :observe}
  end

  @doc false
  @spec record(id :: Ecto.UUID.t(), attrs :: map()) :: {:ok, Run.t()} | {:error, :not_found}
  def record(id, attrs) do
    transaction(fn ->
      case Repo.get(Run, id) do
        %Run{} = run -> {:ok, update(run, attrs)}
        nil -> {:error, :not_found}
      end
    end)
  end

  defp action(%Run{state: state, usage: usage}, _) when state in @terminal and is_map(usage),
    do: {:ok, :stop}

  defp action(%Run{state: state, run_id: nil}, _) when state in @terminal, do: {:ok, :stop}

  defp action(%Run{state: "pending"} = run, _connection) do
    update(run, %{state: "submitting"})
    {:ok, :dispatch}
  end

  defp action(%Run{state: "submitting", prompt: prompt} = run, connection)
       when is_binary(prompt) do
    # A worker that finds an existing claim cannot distinguish a crash just
    # before the send from a lost response. Never recover it by sending again.
    run = update(run, %{prompt: nil, session_id: nil})
    action(run, connection)
  end

  defp action(run, connection) do
    case Cipher.open(connection.credential, Connection.credential_context()) do
      {:ok, key} ->
        {:ok, {:observe, key, run}}

      _ ->
        update(run, %{reason: "credential_unavailable"})
        {:ok, :stop}
    end
  end

  defp insert_run(scope, connection, id, prompt) do
    case Repo.get(Run, id) do
      %Run{connection_id: @connection} ->
        {:ok, id}

      nil ->
        if is_binary(connection.credential) and not outstanding?() do
          %Run{
            id: id,
            connection_id: connection.id,
            connection_revision: connection.revision,
            session_id: scope.auth_session_id,
            state: "pending",
            prompt: Cipher.seal(prompt, Run.prompt_context(id))
          }
          |> Repo.insert!(log: false)

          enqueue(id)
          {:ok, _} = Access.audit(scope, "cloud_agent.submit", id, :allowed)
          {:ok, id}
        else
          {:error, :connection_busy_or_revoked}
        end
    end
  end

  defp outstanding? do
    Repo.exists?(
      from r in Run, where: r.connection_id == ^@connection and r.state not in ^@terminal
    )
  end

  defp unconfigured do
    if Repo.get(Connection, @connection), do: {:error, :connection_changed}, else: :ok
  end

  defp owned_connection(scope) do
    with %Connection{owner_id: owner} = connection <- Repo.get(Connection, @connection),
         {:ok, %Scope{actor_id: ^owner}} <- authorize(scope, connection.project_id) do
      {:ok, connection}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp owned_run(scope, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, _} <- owned_connection(scope),
         %Run{connection_id: @connection} = run <- Repo.get(Run, id) do
      {:ok, run}
    else
      _ -> {:error, :not_found}
    end
  end

  defp configuration(%{
         "project_id" => project_id,
         "credential" => credential,
         "repository" => repository,
         "starting_ref" => starting_ref,
         "model" => model,
         "approved" => approved
       })
       when is_binary(repository) and is_binary(starting_ref) and is_binary(model) and
              approved in ["true", true] do
    with {:ok, project_id} <- Ecto.UUID.cast(project_id),
         :ok <- validate_credential(credential),
         true <- byte_size(repository) <= 200 and Regex.match?(@repo, repository),
         true <- Regex.match?(@sha, starting_ref) and Regex.match?(@model, model) do
      {:ok,
       %{
         project_id: project_id,
         credential: credential,
         repository: repository,
         starting_ref: starting_ref,
         model: model
       }}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp configuration(_), do: {:error, :invalid_request}

  defp validate_credential(credential)
       when is_binary(credential) and byte_size(credential) in 1..1_024 do
    if Regex.match?(~r/\A[\x21-\x7e]+\z/, credential),
      do: :ok,
      else: {:error, :invalid_request}
  end

  defp validate_credential(_), do: {:error, :invalid_request}

  defp authorize(scope, project) do
    Access.pass(fn ->
      with true <- enabled?(),
           %Scope{actor_type: :human, role: "owner"} = current <- Access.current(scope),
           true <- Access.allowed?(scope, :project_configure, project),
           %Project{status: "active"} <- Repo.get(Project, project),
           true <- Access.allowed?(scope, :secret_manage) do
        {:ok, current}
      else
        _ -> {:error, :forbidden}
      end
    end)
  end

  defp owner?(scope) do
    enabled?() and match?(%Scope{actor_type: :human, role: "owner"}, Access.current(scope))
  end

  defp enabled?, do: Commands.writable?() and not ManagedPolicy.managed?()

  defp transactional_result({:ok, _} = result), do: result
  defp transactional_result({:error, reason}), do: Repo.rollback(reason)

  defp transaction(fun) do
    Repo.transact(fn ->
      Access.lock!()
      transactional_result(fun.())
    end)
  end

  defp update(schema, attrs),
    do: schema |> Ecto.Changeset.change(attrs) |> Repo.update!(log: false)

  defp enqueue(id), do: %{id: id} |> Worker.new() |> Oban.insert!()
  defp seal_credential(value), do: Cipher.seal(value, Connection.credential_context())
end
