defmodule Ixway.DataCase do
  @moduledoc """
  This module defines the setup for tests requiring
  access to the application's data layer.

  You may define functions here to be used as helpers in
  your tests.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use Ixway.DataCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.Postgres
  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Gateway.KeyCache

  using do
    quote do
      use Oban.Testing, repo: Ixway.Repo

      alias Ixway.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Ixway.DataCase
    end
  end

  setup tags do
    Ixway.DataCase.setup_sandbox(tags)
    :ok
  end

  @doc "Drops a fixture-owned database, allowing for PostgreSQL's cluster-wide checkpoint."
  @spec drop_database!(config :: keyword()) :: :ok
  def drop_database!(config) do
    :ok = Postgres.storage_down(Keyword.put(config, :timeout, 60_000))
  end

  @doc """
  Sets up the sandbox based on the test tags.
  """
  def setup_sandbox(tags) do
    if not tags[:async], do: clear_auth_denials()
    pid = Sandbox.start_owner!(Ixway.Repo, shared: not tags[:async])

    on_exit(fn ->
      # Off-path credential projection tasks must finish before their shared
      # connection owner exits; a task in flight could otherwise publish the
      # preceding test's authorization snapshot into the next test.
      if not tags[:async], do: KeyCache.await_idle()
      Sandbox.stop_owner(pid)

      if not tags[:async] do
        clear_auth_denials()
        reset_key_cache()
      end
    end)

    # The sandbox isolates Postgres and nothing else. The application's
    # coalescing broadcasters are one instance per node and deliver on a
    # timer, so anything this test buffered can surface inside the *next*
    # module's test unless it is pushed out now, while nobody is subscribed.
    # Non-destructive; see `Ixway.GlobalState` for why the destructive half is
    # opt-in instead.
    Ixway.GlobalState.drain_on_exit(tags)
  end

  @doc """
  Lets the manager's key cache read committed peer changes in a synchronous cluster test.

  A shared sandbox transaction would hold the authority lock until teardown,
  blocking the very next write on a peer. Give only the cache and its refresh
  tasks a dedicated connection, independent of the test's unboxed writes.
  """
  @spec allow_committed_key_refreshes!() :: :ok
  def allow_committed_key_refreshes! do
    {:ok, owner} = Agent.start(fn -> :ok = Sandbox.checkout(Ixway.Repo, sandbox: false) end)

    on_exit(fn ->
      try do
        KeyCache.await_idle()
        reset_key_cache()
      after
        Agent.stop(owner)
      end
    end)

    :ok = Sandbox.allow(Ixway.Repo, owner, KeyCache)
  end

  # Keys a synchronous test created or warmed belong to its rolled-back
  # transaction, but the credential snapshot is node-global. Left installed, a
  # role key such as `ask` answers `Keys.key_for_role/1` in the next module.
  # Tests boot with `warm_caches: false`, so the boot snapshot is empty.
  defp reset_key_cache do
    started = System.monotonic_time(:millisecond)
    :ok = KeyCache.install_snapshot(KeyCache.snapshot_ticket(), [], started)
  end

  # Shared fixture addresses belong to a sandbox transaction, not the whole
  # VM. SQL rollback cannot expire a denial cached from that transaction.
  # Keep production caching enabled and clear only its denial namespace
  # between synchronous owners; admission/usage counters remain untouched.
  defp clear_auth_denials do
    table = Ixway.RateLimiter.table()

    if :ets.whereis(table) != :undefined do
      :ets.match_delete(table, {{{:blocked, {:auth, :_}}, 0}, :_, :_})
    end

    :ok
  end

  @doc """
  A helper that transforms changeset errors into a map of messages.

      assert {:error, changeset} = Accounts.create_user(%{password: "short"})
      assert "password is too short" in errors_on(changeset).password
      assert %{password: ["password is too short"]} = errors_on(changeset)

  """
  def errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
