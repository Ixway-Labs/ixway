defmodule Ixway.Admin.Operations.ChangeRestore do
  @moduledoc """
  Restore a setting to a value from its change log: by default the value a
  recorded change replaced (an undo), or with `"to": "after"` the value it
  wrote. The ADR-0281 tier table's "restore a change"; Tier 2.

  This restores one configuration change, never the installation
  (`Ixway.Installation.Restore` and backups stay on the never-list,
  decision 7). It restores what the page Restore restores, setting changes
  (decision 5: "Restore covers what it covered before"). Project, key,
  envelope, profile and price changes record display summaries, not
  writable values, so their ids are refused, as are credential changes.

  A plan restores only the settings `setting.change` may change
  (`Ixway.Admin.Operations.SettingChange.refusal/1`, same words). The
  topology document is refused outright: restoring a whole providers and
  routing document is too broad for a plan. The page keeps its broader
  Restore.

  The write is `Ixway.Operator.SettingRestore.restore_checked/6`, the page
  Restore's own, fenced on the setting's edit revision, recording
  `Ixway.Changes.source/1` (`"mcp"` under an applying plan). See
  `Ixway.Admin.Operation`.
  """
  @behaviour Ixway.Admin.Operation

  alias Ixway.{Access, Changes, Repo}
  alias Ixway.Admin.Operations.SettingChange, as: SettingOperation
  alias Ixway.Changes.Change
  alias Ixway.Operator.{Refusal, SecretChange, SettingChange}
  alias Ixway.Operator.{SettingPresentation, SettingRestore, Settings}

  @topology "gateway.topology"

  @impl true
  def kind, do: "change.restore"

  @impl true
  def tier, do: 2

  @impl true
  def summary,
    do:
      ~s(Restore a setting from its change log: {"change_id", "to": "before"} undoes that ) <>
        ~s[change (the default); "to": "after" restores the value it set. Take ids from ] <>
        "recent_changes. Only setting changes a plan may make can be restored."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "change_id" => %{
          "type" => "string",
          "description" => "A setting change's id, as recent_changes lists it."
        },
        "to" => %{
          "type" => "string",
          "enum" => ["before", "after"],
          "description" =>
            "before (default) restores the value the change replaced; after restores the value it set."
        }
      },
      "required" => ["change_id"],
      "additionalProperties" => false
    }

  @impl true
  def cast(%{"change_id" => id} = args) when is_binary(id) do
    with :ok <- known_keys(args),
         {:ok, uuid} <- uuid(id),
         {:ok, to} <- side(Map.get(args, "to", "before")) do
      {:ok, %{"change_id" => uuid, "to" => to}}
    end
  end

  def cast(_args), do: {:error, "Name the change as \"change_id\", from recent_changes."}

  defp known_keys(args) do
    case Map.keys(args) -- ~w(change_id to) do
      [] -> :ok
      extra -> {:error, "Unknown arguments: #{Enum.join(Enum.sort(extra), ", ")}."}
    end
  end

  defp uuid(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, "\"change_id\" is not a change id; take one from recent_changes."}
    end
  end

  defp side(to) when to in ["before", "after"], do: {:ok, to}
  defp side(_to), do: {:error, "\"to\" must be \"before\" or \"after\"."}

  @impl true
  def may_plan?(scope), do: SettingOperation.may_plan?(scope)

  # The setting's own authority, without assurance. An id that names no
  # setting change is left to `describe/2`, whose sentence says why, for
  # anyone who could plan some setting change.
  @impl true
  def permitted?(scope, %{"change_id" => id}) do
    case SettingRestore.fetch(id) do
      nil ->
        may_plan?(scope)

      %SettingChange{setting_key: key} ->
        Access.permitted_for?(
          scope,
          Settings.effective_authority(scope, Settings.authority(key)),
          nil
        )
    end
  end

  def permitted?(_scope, _params), do: false

  @impl true
  def describe(scope, %{"change_id" => id, "to" => to}) do
    with {:ok, change} <- restorable(id),
         {:ok, value} <- restored(change, to) do
      setting = setting(change.setting_key)

      {:ok,
       %{
         label: "Restore a setting",
         target: "#{setting.label} (#{setting.key})",
         before: SettingPresentation.before_text(setting),
         after: after_text(setting, change, to),
         consequences:
           SettingPresentation.review_consequences(setting, value) ++
             [provenance(scope, change, to)],
         fence: Settings.revision(setting.key),
         egress: []
       }}
    end
  end

  def describe(_scope, _params),
    do: {:error, "Name the change as \"change_id\", from recent_changes."}

  @impl true
  def apply(scope, %{"change_id" => id, "to" => to}, fence) when is_integer(fence) do
    with {:ok, change} <- restorable(id),
         {:ok, _value} <- restored(change, to),
         {:ok, _resolved} <-
           scope
           |> SettingRestore.restore_checked(
             id,
             side!(to),
             fence,
             Changes.source("settings_restore"),
             key: change.setting_key
           )
           |> refused(change.setting_key) do
      setting = setting(change.setting_key)
      {:ok, %{summary: "#{setting.label} restored to #{after_text(setting, change, to)}"}}
    end
  end

  def apply(_scope, _params, _fence), do: {:error, "The plan's fence is not a setting revision."}

  # A setting change a plan may restore, or the sentence why not.
  defp restorable(id) do
    case SettingRestore.fetch(id) do
      nil ->
        {:error, unknown(id)}

      %SettingChange{setting_key: @topology} ->
        {:error,
         "#{@topology} is the whole providers and routing document; restoring it is too broad " <>
           "for a plan. Restore it from its History in Settings, or plan the provider or " <>
           "routing change itself."}

      %SettingChange{setting_key: key} = change ->
        case SettingOperation.refusal(key) do
          nil -> {:ok, change}
          message -> {:error, message}
        end
    end
  end

  defp unknown(id) do
    if Repo.get(Change, id) || Repo.get(SecretChange, id),
      do: "Only setting changes can be restored by a plan.",
      else: "No setting change has that id; take one from recent_changes."
  end

  # The value the restore writes, cast as a save would: `:reset` for the default.
  defp restored(change, to) do
    case SettingRestore.restored_value(change, side!(to)) do
      nil ->
        {:ok, :reset}

      %{"value" => stored} ->
        case Settings.cast(change.setting_key, stored) do
          {:ok, value} ->
            {:ok, value}

          {:error, reason} ->
            {:error,
             "That value of #{change.setting_key} can no longer be restored: " <>
               "#{Refusal.sentence(reason)}."}
        end

      _unreadable ->
        {:error, "That change of #{change.setting_key} recorded no value to restore."}
    end
  end

  defp side!("before"), do: :before
  defp side!("after"), do: :after

  defp after_text(setting, change, to),
    do: SettingPresentation.value_text(setting, SettingRestore.restored_value(change, side!(to)))

  defp provenance(scope, change, "before"),
    do:
      "Restores the value from before the change of #{at(change)} " <>
        "(changed by #{who(scope, change)} through #{change.source})."

  defp provenance(scope, change, "after"),
    do:
      "Restores the value set at #{at(change)} " <>
        "(changed by #{who(scope, change)} through #{change.source})."

  defp at(%SettingChange{inserted_at: at}), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")

  defp who(%{user: %{id: id}}, %SettingChange{changed_by_id: id}) when is_binary(id), do: "you"
  defp who(_scope, %SettingChange{changed_by_id: nil}), do: "automation"
  defp who(_scope, _change), do: "a person"

  defp setting(key) do
    definition = Enum.find(Settings.definitions(), &(&1.key == key))
    {:ok, resolved} = Settings.resolve(key)
    Map.merge(definition, resolved)
  end

  defp refused({:ok, _} = ok, _key), do: ok

  defp refused({:error, :stale_revision}, key),
    do: {:error, "#{key} changed after this plan was made; propose the plan again."}

  defp refused({:error, reason}, key),
    do: {:error, "#{key} was not restored: #{Refusal.sentence(reason)}."}
end
