defmodule Ixway.SharedRuntime.PeerFixture do
  @moduledoc false
  @behaviour Ixway.SharedRuntime.Adapter

  alias Ixway.Repo
  alias Ixway.SharedRuntime.{Context, KeyAuthority, QueryPolicy, SQL, TestAdapter}

  def start(repo_options, boot) do
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    # One immutable boot identity for this disposable peer. Every tenant
    # credential still has to verify independently against its assignment.
    Application.put_env(:ixway, __MODULE__, boot)
    {:ok, repo} = Repo.start_link(Keyword.put(repo_options, :name, Repo))
    Process.unlink(repo)
    {:ok, repo}
  end

  @impl true
  defdelegate contract_version(), to: TestAdapter

  @impl true
  defdelegate resolve(evidence, purpose), to: TestAdapter

  @impl true
  defdelegate sql_credential(context, access), to: TestAdapter

  @impl true
  def validate(%Context{boot_id: boot} = context) do
    if Application.fetch_env!(:ixway, __MODULE__) == boot,
      do: TestAdapter.validate(context),
      else: {:error, :unauthenticated}
  end

  def query_policy(context) do
    case Context.within(__MODULE__, context, fn -> QueryPolicy.read(__MODULE__, Repo) end) do
      {:ok, result} -> result
      error -> error
    end
  end

  def key_authority(cell, boot) do
    options = [
      adapter: __MODULE__,
      cell_id: cell,
      boot_id: boot,
      repo: Repo,
      max_assignments: 2,
      max_keys: 2
    ]

    {:ok, pid} = KeyAuthority.start_link(options)
    Process.unlink(pid)
    :ok
  end

  def key_refresh(context), do: KeyAuthority.refresh(context)

  def key_check(snapshot, token) do
    check = TestAdapter.issue(%{Map.from_struct(snapshot) | purpose: :gateway_key_check})

    case Context.within(__MODULE__, check, fn -> KeyAuthority.verify(token) end) do
      {:ok, result} -> result
      error -> error
    end
  end

  def projects(context) do
    SQL.transact(__MODULE__, context, Repo, :read, fn ->
      [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows

      labels =
        Repo.query!("SELECT label FROM tenant_fixture.projects ORDER BY label", [],
          cache_statement: "ixway_peer_projects"
        ).rows

      {:ok, {backend, labels}}
    end)
  end
end
