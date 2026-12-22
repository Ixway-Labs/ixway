defmodule IxwayWeb.Configure.Save do
  @moduledoc """
  History's Restore, and the words for a refusal.

  Rows stage their changes and the review bar saves them
  (`IxwayWeb.Configure.Review`). Restore is the one immediate write a row
  keeps: a deliberate one-click undo of a value the setting once held,
  checked like any save through `Ixway.Operator.SettingRestore.restore_checked/6`
  (the write a control-MCP plan's `change.restore` uses) and fenced on the
  revision the drawer was rendered with.
  Every refusal reaches the reader through `describe_failure/1`, never as a
  raw term.
  """

  import Phoenix.LiveView, only: [put_flash: 3]

  alias Ixway.Operator.{Refusal, SettingRestore, Settings}
  alias IxwayWeb.Configure.Review

  @doc "The events this module answers."
  @spec events() :: [String.t()]
  def events, do: ~w(restore_setting)

  @doc "Restores one setting row to a value from its History, then reloads the page."
  @spec handle_event(event :: String.t(), params :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  # Restore is a checked write of a value this setting once held: the same
  # authority, assurance, environment and managed checks as a save, fenced on
  # the revision the History drawer was rendered with. The change must be one
  # of this setting's own; an id from another setting restores nothing.
  #
  # History restores the value a change wrote. Setup's recent changes pass
  # `to=before`, which restores the value the change replaced (`nil`, the
  # default, when nothing was stored): an undo, through the same write.
  def handle_event("restore_setting", %{"key" => key, "change" => id} = params, socket) do
    scope = socket.assigns.current_scope
    revision = edit_version(params["revision"])

    result =
      SettingRestore.restore_checked(
        scope,
        id,
        side(params["to"]),
        revision,
        "settings_restore",
        key: key
      )

    case result do
      {:ok, _setting} ->
        {:noreply,
         socket
         |> put_flash(:info, "#{setting_label(key)} restored. It is in effect now.")
         |> Review.reload()}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "#{setting_label(key)} was not restored: #{describe_failure(reason)}."
         )}
    end
  end

  defp side("before"), do: :before
  defp side(_after), do: :after

  @doc "The revision a form posted, or `nil` when it posted none a write can fence on."
  @spec edit_version(value :: term()) :: integer() | nil
  def edit_version(value) when is_integer(value), do: value

  def edit_version(value) when is_binary(value) do
    case Integer.parse(value) do
      {version, ""} -> version
      _ -> nil
    end
  end

  def edit_version(_), do: nil

  @doc """
  One place a refusal becomes words: `Ixway.Operator.Refusal.sentence/1`, the
  same text a control-MCP plan states. A changeset keeps the page's own field
  wording. The catch-all is what keeps an unanticipated reason from raising
  inside the LiveView and remounting it over whatever the operator had typed.
  """
  @spec describe_failure(reason :: term()) :: String.t()
  def describe_failure(%Ecto.Changeset{} = changeset), do: errors(changeset)
  def describe_failure(reason), do: Refusal.sentence(reason)

  @doc "A setting's label, or its key when this version declares no such setting."
  @spec setting_label(key :: String.t()) :: String.t()
  def setting_label(key) do
    Enum.find_value(Settings.definitions(), key, &(&1.key == key && &1.label))
  end

  @doc "A changeset's errors as one sentence."
  @spec errors(changeset :: Ecto.Changeset.t()) :: String.t()
  def errors(changeset) do
    changeset
    |> IxwayWeb.ChangesetErrors.to_map()
    |> Enum.map_join("; ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)
  end

  @doc "Changeset error tuples as one sentence, each led by its field."
  @spec describe_errors(errors :: keyword()) :: String.t()
  def describe_errors(errors) do
    Enum.map_join(errors, "; ", fn {field, {message, opts}} ->
      "#{field |> Atom.to_string() |> String.replace("_", " ")} #{Refusal.interpolate({message, opts})}"
    end)
  end
end
