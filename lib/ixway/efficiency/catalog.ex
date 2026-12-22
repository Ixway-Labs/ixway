defmodule Ixway.Efficiency.Catalog do
  @moduledoc """
  Immutable, byte-verified research definitions shipped with the release.

  Each release lives in `priv/efficiency/v<catalog version>/` and is never
  edited after it ships: findings and stored type rows cite a definition by
  `(type_id, type_version)` and its hash. A new release carries unchanged
  definitions forward byte for byte, keeping their type version, and gives a
  changed definition a new type version.

  `definitions/0` is the current release. Older releases stay loadable so a
  finding established under an earlier type version still resolves to the
  definition it cites. A definition is `enabled` exactly when
  `Ixway.Efficiency.Method` registers an executable method that measures
  that type version.
  """
  alias Ixway.{BoundedFile, Repo}
  alias Ixway.Efficiency.{Method, Type}
  import Ecto.Query

  @current "0.2.0"
  @releases ["0.2.0", "0.1.0"]

  @doc "The current catalog release."
  @spec version() :: String.t()
  def version, do: @current

  @doc "Every shipped catalog release, newest first."
  @spec releases() :: [String.t()]
  def releases, do: @releases

  @doc "Lists the verified definitions from the current catalog release."
  @spec definitions() :: [map()]
  def definitions, do: definitions(@current)

  @doc "The definitions of one shipped release."
  @spec definitions(release :: String.t()) :: [map()]
  def definitions(release) when release in @releases do
    root = Application.app_dir(:ixway, "priv/efficiency/v" <> release)
    {:ok, manifest_bytes} = BoundedFile.read(Path.join(root, "manifest.json"), 65_536)
    manifest = Jason.decode!(manifest_bytes)

    if manifest["catalog_version"] != release,
      do: raise("efficiency catalog release #{release} declares another version")

    Enum.map(manifest["definitions"], &load(root, &1))
  end

  defp load(root, entry) do
    {:ok, bytes} = BoundedFile.read(Path.join(root, entry["file"]), 65_536)
    hash = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    if hash != entry["sha256"], do: raise("efficiency catalog definition hash mismatch")
    definition = Jason.decode!(bytes)

    if {definition["type_id"], definition["type_version"]} !=
         {entry["type_id"], entry["type_version"]},
       do: raise("efficiency catalog manifest does not match its definition")

    definition
    |> Map.put("definition_hash", hash)
    |> Map.put("enabled", measured?(definition))
  end

  defp measured?(definition) do
    case Method.fetch(definition["type_id"]) do
      {:ok, method} -> method.type_version() == definition["type_version"]
      :error -> false
    end
  end

  @doc """
  Stores every shipped `(type_id, type_version)` once. A version shipped by
  two releases must have identical bytes; a stored row with another hash
  rolls the transaction back.
  """
  @spec persist!() :: :ok
  def persist! do
    for definition <- shipped() do
      row = %{
        id: Ecto.UUID.generate(),
        type_id: definition["type_id"],
        type_version: definition["type_version"],
        definition_hash: definition["definition_hash"],
        definition: Map.drop(definition, ["definition_hash", "enabled"]),
        inserted_at: DateTime.utc_now()
      }

      Repo.insert_all(Type, [row], on_conflict: :nothing)

      stored =
        Repo.one!(
          from t in Type, where: t.type_id == ^row.type_id and t.type_version == ^row.type_version
        )

      if stored.definition_hash != row.definition_hash, do: Repo.rollback(:type_version_conflict)
    end

    :ok
  end

  @doc "Each shipped type version once, from the newest release that ships it."
  @spec shipped() :: [map()]
  def shipped do
    @releases
    |> Enum.flat_map(&definitions/1)
    |> Enum.group_by(&{&1["type_id"], &1["type_version"]})
    |> Enum.map(fn {_identity, [newest | _] = copies} ->
      if Enum.any?(copies, &(&1["definition_hash"] != newest["definition_hash"])),
        do: raise("efficiency catalog type version shipped with different bytes")

      newest
    end)
  end

  @doc "Returns the definition for the default replay detection method."
  @spec replay() :: map()
  def replay, do: definition(Method.default().type_id())

  @doc "One current definition by type id, or nil."
  @spec definition(type_id :: String.t()) :: map() | nil
  def definition(type_id), do: Enum.find(definitions(), &(&1["type_id"] == type_id))

  @doc """
  The shipped definition a finding cites, by type id and type version; nil
  version means the current one.
  """
  @spec definition(type_id :: String.t(), type_version :: String.t() | nil) :: map() | nil
  def definition(type_id, nil), do: definition(type_id)

  def definition(type_id, type_version) do
    Enum.find_value(@releases, fn release ->
      Enum.find(
        definitions(release),
        &(&1["type_id"] == type_id and &1["type_version"] == type_version)
      )
    end)
  end
end
