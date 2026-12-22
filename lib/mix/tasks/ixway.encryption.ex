defmodule Mix.Tasks.Ixway.Encryption do
  @shortdoc "Inventories or rotates durable encrypted stores without exposing values"
  @moduledoc """
  `mix ixway.encryption inventory` reports store/column/key IDs and row counts.
  `mix ixway.encryption rotate` re-encrypts all live stores with the current key.

  Configure `IXWAY_ENCRYPTION_KEYS` as a JSON object of named base64 32-byte
  keys and `IXWAY_ENCRYPTION_CURRENT_KEY` as the new-write ID. Keep old keys
  present while rotating. Historical browser roots may be supplied through
  `IXWAY_ENCRYPTION_LEGACY_ROOTS` solely to read legacy ciphertext. No material
  or decrypted values are printed. Run in a dedicated maintenance release
  process with ordinary work queues disabled, rather than a development shell
  that starts another consumer against a live development node.

  Live inventory does not inventory offline backups. Qualify a restore and
  retain custody of every key required by retained backups before retiring it.
  """
  use Mix.Task
  alias Ixway.Security.Rotation

  @impl true
  def run([action]) when action in ["inventory", "rotate"] do
    Mix.Task.run("app.start")

    if action == "rotate" do
      case Rotation.rotate() do
        {:ok, count} ->
          Mix.shell().info("Re-encrypted #{count} rows under the current key.")

        {:error, %{store: store, field: field}} ->
          Mix.raise(
            "Rotation refused unreadable ciphertext in #{store}.#{field}; committed batches remain usable."
          )

        {:error, _} ->
          Mix.raise("Rotation requires an independent current encryption key.")
      end
    end

    Enum.each(Rotation.inventory(), fn item ->
      Mix.shell().info("#{item.store}.#{item.field} key=#{item.key_id} rows=#{item.count}")
    end)
  end

  def run(_args), do: Mix.raise("Usage: mix ixway.encryption inventory|rotate")
end
