defmodule Ixway.Gateway.RoutingPolicy do
  @moduledoc """
  The one table the request path reads for a routing default that came from
  below the key — the key's principal, the nearest ancestor unit that
  carries one (ADR-0086 decision 3), or the key's project (ADR-0250
  decision 4).

  Keyed by virtual key id and holding the *effective* answer, already
  resolved: the intent name, which level supplied it, and the ids and path a
  decision records as its provenance. The plug reads it exactly once, on the
  branch it already takes when a key carries no `default_intent` of its own.

  ## It reads nothing

  No Postgres, no `Ixway.Org.*` — `.reach.exs` forbids a request-path module
  from reaching either, and this module honours both by construction rather
  than by exception, which is why ADR-0086 adds no `except` entry and no new
  rule. `Ixway.Org.RoutingPolicy.warm/0` is what fills it: an org-model
  reader that walks principals, memberships and units and calls
  `replace_all/1` — an ETS write, which those rules never touched. It is the
  third occupant of the arrangement `Ixway.Capabilities.warm/0` and
  `Ixway.Observe.ObservedModels` already use.

  ## Every read tolerates an absent table

  `lookup/1` answers `:none` when the table does not exist, and never raises.
  This is not defensive habit: a dev gateway reloads `lib/` on the next
  request after a merge, *before* the operator restarts the supervision tree,
  so the plug can run this code while the GenServer that owns the table has
  not started. A raise there would 500 every request that reaches the
  key-default branch — which is every passthrough request.

  An empty table is the OSS default and answers `:none` to everything: no
  principal and no unit carries a default, so nothing changes.
  """

  use GenServer

  @table __MODULE__.Entries

  @type level :: :principal | :unit | :project

  @typedoc """
  The effective default for one key. `unit_id` and `unit_path` are nil at the
  principal level — a principal's own default names no unit — and both are
  set at the unit level, naming the ancestor that actually supplied the
  intent rather than the unit the principal is a member of.

  `override` is ADR-0090 decision 3: the level that supplied this intent
  declared it an override, so it beats the key's own `default_intent` rather
  than yielding to it. It is always present and `false` for an ordinary
  default, so the plug reads the flag rather than guessing from its absence.
  """
  @type entry :: %{
          required(:intent) => String.t(),
          required(:level) => level(),
          required(:principal_id) => Ecto.UUID.t() | nil,
          required(:unit_id) => Ecto.UUID.t() | nil,
          required(:unit_path) => String.t() | nil,
          optional(:project_id) => Ecto.UUID.t(),
          required(:override) => boolean()
        }

  @doc "Starts the local table of routing defaults inherited by each virtual key."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The ETS table name, for tests and for `:ets.info/1`."
  @spec table() :: atom()
  def table, do: @table

  @doc """
  The effective default for a virtual key id, or `:none`.

  One ETS read. `:none` covers all three ways a key has no default below
  itself: no principal is bound to it, the principal and every ancestor unit
  is silent, and the table has not been filled (or does not exist) yet.
  """
  @spec lookup(key_id :: Ecto.UUID.t()) :: {:ok, entry()} | :none
  def lookup(key_id) when is_binary(key_id) do
    case :ets.lookup(@table, key_id) do
      [{_key_id, entry}] -> {:ok, entry}
      [] -> :none
    end
  rescue
    ArgumentError -> :none
  end

  def lookup(_key_id), do: :none

  # One ETS read, and the only cost a deployment that sets no default pays
  # (ADR-0086 decision 7) — taken *before* the key's own default rather than
  # after it (ADR-0090 decision 3). `Ixway.Org.RoutingPolicy` projected the
  # answer; nothing here reaches the org model or Postgres.
  #
  # The order is what the override is. An entry the projection marked
  # `override: true` is an operator's explicit cascade and beats the key,
  # carrying the displaced key default onto the record; anything else yields
  # to the key exactly as ADR-0086 wrote it. A deployment with no overrides
  # pays the same single read, in a different place.
  @doc "Resolves key and projected organization defaults for both discovery and dispatch."
  @spec default_for(map()) :: {:ok, map()} | :none
  def default_for(%{id: id} = key), do: default_for(key, lookup(id))

  @doc """
  The same answer from a projected entry the caller already holds, rather
  than this table's: pure. `Ixway.Org.RoutingPolicy.explain/1` hands it the
  entry it resolved from Postgres, so the explanation an operator reads and
  the answer a request gets come from one rule.
  """
  @spec default_for(key :: map(), projected :: {:ok, entry()} | :none) :: {:ok, map()} | :none
  def default_for(key, {:ok, %{override: true} = policy}),
    do: {:ok, policy_default(policy, displaced(key))}

  def default_for(key, {:ok, policy}), do: key_default(key, {:ok, policy_default(policy, nil)})
  def default_for(key, :none), do: key_default(key, :none)

  # A key naming its own default never falls through to the levels below it:
  # a dangling name there fails open to the client's model rather than
  # deferring, because falling through would make a typo change *which*
  # policy applies instead of making the typo visible (ADR-0086 decision 1).
  defp key_default(%{default_intent: name, id: id}, _otherwise) when is_binary(name),
    do: {:ok, %{level: :key_default_intent, intent: name, subject_id: id, policy: nil}}

  defp key_default(_key, otherwise), do: otherwise

  # What the override displaced, for the record (ADR-0090 decision 4). An
  # override that displaced nothing records `override: true` alone.
  defp displaced(%{default_intent: name}) when is_binary(name),
    do: %{level: "key_default", intent: name}

  defp displaced(_key), do: nil

  defp policy_default(%{level: :principal} = policy, displaced) do
    %{
      level: :principal_default_intent,
      intent: policy.intent,
      subject_id: policy.principal_id,
      policy: with_displaced(policy, displaced)
    }
  end

  defp policy_default(%{level: :unit} = policy, displaced) do
    %{
      level: :unit_default_intent,
      intent: policy.intent,
      subject_id: policy.unit_id,
      policy: with_displaced(policy, displaced)
    }
  end

  # ADR-0250 decision 4: the key's project. `principal_id` is nil when the
  # key is bound to nobody, the one level that applies to such a key.
  defp policy_default(%{level: :project} = policy, displaced) do
    %{
      level: :project_default_intent,
      intent: policy.intent,
      subject_id: policy.project_id,
      policy: with_displaced(policy, displaced)
    }
  end

  defp with_displaced(policy, nil), do: policy
  defp with_displaced(policy, displaced), do: Map.put(policy, :displaced, displaced)

  @doc """
  Replaces every entry in one step.

  Entries are `{key_id, entry}`. Replace rather than merge: the projection is
  rebuilt wholesale from the org model, and a key whose principal's default
  was cleared — or whose membership ended — has to *disappear* here, not
  linger as the last thing anyone wrote.

  **Upsert, then prune what is no longer projected — never
  `delete_all_objects/1` first.** The projection rebuilds on every sweep and
  every org event, and a `lookup/1` landing between a blanking delete and the
  insert would answer `:none`: the request would route to the client's own
  model and settle `resolved_via: :explicit` carrying no `policy` at all,
  which is byte-identical to a deployment that configures no default. The
  provenance audit cannot see that either, because there is no recorded
  subject to disagree with — so the one request the operator's control did
  not reach is the one request nothing records. `Ixway.Gateway.Keys` deletes
  only the diff for the same reason, and `Ixway.Gateway.Budget`'s comment
  tolerating the race says *soft-limit semantics* out loud. A routing default
  is not soft. Every key is therefore continuously either its old entry or
  its new one.
  """
  @spec replace_all([{Ecto.UUID.t(), entry()}]) :: :ok
  def replace_all(entries) when is_list(entries) do
    ensure_table()
    :ets.insert(@table, entries)
    fresh = MapSet.new(entries, &elem(&1, 0))

    for {key_id, _entry} <- :ets.tab2list(@table), not MapSet.member?(fresh, key_id) do
      :ets.delete(@table, key_id)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Every entry, for tests and operator inspection."
  @spec all() :: [{Ecto.UUID.t(), entry()}]
  def all do
    :ets.tab2list(@table)
  rescue
    ArgumentError -> []
  end

  @doc "Forgets every entry. For tests and a deliberate operator reset."
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  @spec ensure_table() :: :ok
  def ensure_table do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def init(_opts) do
    ensure_table()
    {:ok, %{}}
  end
end
