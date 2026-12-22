defmodule Ixway.Operator.SettingRestore do
  @moduledoc """
  Restoring one setting to a value from its change log: History's Restore,
  Setup's undo and a control-MCP plan's `change.restore` share this write.

  A setting change-log row (`operator_setting_changes`) records the value a
  change replaced (`old_value`) and the value it wrote (`new_value`); `nil`
  on either side is the default. Restoring `:before` writes the replaced value back (an undo);
  restoring `:after` writes the value the change set. A `nil` value restores
  the default through `Ixway.Operator.Settings.reset_checked/4`, any other
  through `put_checked/5`, so authority, assurance, environment and managed
  checks and the revision fence are the ordinary checked save's. The caller
  names the source the new change-log row records.

  This is a single setting's change, never the installation's backups or
  restore (`Ixway.Installation.Restore`). Which settings a plan may restore
  is the plan operation's rule (`Ixway.Admin.Operations.ChangeRestore`); this
  function serves the broader page Restore too.
  """

  alias Ixway.Operator.{SettingChange, Settings}
  alias Ixway.Repo

  @typedoc "Which side of a change to restore: the value it replaced, or the value it wrote."
  @type side :: :before | :after

  @doc """
  The setting change `id`, or nil when there is none. With `key`, only a
  change of that setting: an id from another setting finds nothing.
  """
  @spec fetch(id :: term(), key :: String.t() | nil) :: SettingChange.t() | nil
  def fetch(id, key \\ nil)

  def fetch(id, key) when is_binary(id) and (is_binary(key) or is_nil(key)) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} when is_nil(key) -> Repo.get(SettingChange, uuid)
      {:ok, uuid} -> Repo.get_by(SettingChange, id: uuid, setting_key: key)
      :error -> nil
    end
  end

  def fetch(_id, _key), do: nil

  @doc "The stored value restoring `side` of `change` writes: `%{\"value\" => v}`, or nil for the default."
  @spec restored_value(change :: SettingChange.t(), side :: side()) :: map() | nil
  def restored_value(%SettingChange{old_value: old}, :before), do: old
  def restored_value(%SettingChange{new_value: new}, :after), do: new

  @doc """
  Restores `side` of setting change `change_id` as `scope`, fenced on the
  setting's edit revision `expected_revision`, recording `source`.

  Options: `key:` restricts the restore to a change of that setting (a page
  row passes its own key). Returns what the checked write returns, or
  `{:error, :unknown_change}` when no such change exists. A stored value that
  no longer casts to the setting's type is refused with `Settings.cast/2`'s
  reason.
  """
  @spec restore_checked(
          scope :: term(),
          change_id :: term(),
          side :: side(),
          expected_revision :: integer() | nil,
          source :: String.t(),
          opts :: keyword()
        ) :: {:ok, map()} | {:error, term()}
  def restore_checked(scope, change_id, side, expected_revision, source, opts \\ [])
      when side in [:before, :after] and is_binary(source) do
    case fetch(change_id, Keyword.get(opts, :key)) do
      nil ->
        {:error, :unknown_change}

      %SettingChange{setting_key: key} = change ->
        write(scope, key, restored_value(change, side), expected_revision, source)
    end
  end

  defp write(scope, key, nil, revision, source),
    do: Settings.reset_checked(scope, key, revision, source)

  defp write(scope, key, %{"value" => stored}, revision, source) do
    with {:ok, value} <- Settings.cast(key, stored),
         do: Settings.put_checked(scope, key, value, revision, source)
  end

  defp write(_scope, _key, _unreadable, _revision, _source), do: {:error, :unknown_change}
end
