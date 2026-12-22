defmodule Ixway.Security.Rotation do
  @moduledoc """
  Inventory and resumable re-encryption of every durable encrypted store.

  Inventory returns only store/column/key IDs and counts. Rotation holds row
  locks, writes through the current independent key, and commits bounded
  batches. A failure leaves already committed batches usable and refuses the
  unreadable batch. Keeping all reading keys configured makes reruns safe.

  This is deployment maintenance, invoked locally by the release operator;
  it conveys no customer-facing administration or hosted tenancy authority.
  Do not retire an old key until inventory is empty for it and a restore of
  backups that require it has been qualified. Backup custody is independent
  of the live database and browser session signing root.
  """

  import Ecto.Query
  alias Ixway.Accounts.{MFA, User, UserToken}
  alias Ixway.Batches.{Batch, Cipher, Item}
  alias Ixway.CloudAgents.{Connection, Run}
  alias Ixway.Codex.Account
  alias Ixway.Operator.{Secret, Secrets}
  alias Ixway.Repo
  alias Ixway.Security.Keyring

  @batch_size 100
  @stores [
    {Secret, :name, [:ciphertext], :operator},
    {Batch, :id, [:credential, :native_config], :cipher},
    {Item, :id, [:payload, :result], :cipher},
    {Account, :id, [:credentials], :cipher},
    {Connection, :id, [:credential], :cipher},
    {Run, :id, [:prompt], :cipher},
    {User, :id, [:totp_secret], :mfa},
    {UserToken, :id, [:token], :mfa}
  ]

  @doc "Counts live ciphertext by store, column and key ID without exposing values."
  @spec inventory() :: [
          %{store: String.t(), field: String.t(), key_id: String.t(), count: pos_integer()}
        ]
  def inventory do
    @stores
    |> Enum.flat_map(fn store -> inventory_store(store, nil, %{}) end)
    |> Enum.sort_by(&{&1.store, &1.field, &1.key_id})
  end

  @doc "Re-encrypts old rows under the configured current key, with bounded commits."
  @spec rotate() ::
          {:ok, non_neg_integer()}
          | {:error,
             :encryption_key_unavailable
             | %{store: String.t(), field: String.t(), reason: :invalid_ciphertext}}
  def rotate do
    with :ok <- Keyring.require_key() do
      Enum.reduce_while(@stores, {:ok, 0}, &rotate_next_store/2)
    end
  end

  defp rotate_next_store(store, {:ok, total}) do
    case rotate_store(store, nil, 0) do
      {:ok, changed} -> {:cont, {:ok, total + changed}}
      error -> {:halt, error}
    end
  end

  defp inventory_store({schema, _primary, fields, kind} = store, cursor, counts) do
    case rows(store, cursor, false) do
      [] ->
        Enum.map(counts, fn {{field, id}, count} ->
          %{store: schema.__schema__(:source), field: to_string(field), key_id: id, count: count}
        end)

      rows ->
        counts = Enum.reduce(rows, counts, &inventory_row(&1, fields, kind, &2))
        inventory_store(store, last_cursor(store, rows), counts)
    end
  end

  defp inventory_row(row, fields, kind, counts),
    do: Enum.reduce(fields, counts, &inventory_field(row, &1, kind, &2))

  defp inventory_field(row, field, kind, counts) do
    case Map.get(row, field) do
      nil -> counts
      bytes -> Map.update(counts, {field, key_id(row, bytes, kind)}, 1, &(&1 + 1))
    end
  end

  defp rotate_store(store, cursor, total) do
    result =
      Repo.transact(fn ->
        rows = rows(store, cursor, true)

        with {:ok, changed} <- rotate_rows(store, rows),
             do: {:ok, {last_cursor(store, rows), changed, rows}}
      end)

    case result do
      {:ok, {_cursor, count, []}} ->
        {:ok, total + count}

      {:ok, {next, count, rows}} ->
        publish_rotated(store, rows)
        rotate_store(store, next, total + count)

      error ->
        error
    end
  end

  defp rows({schema, primary, _fields, _kind}, cursor, lock?) do
    query = from r in schema, order_by: field(r, ^primary), limit: @batch_size
    query = if cursor, do: where(query, [r], field(r, ^primary) > ^cursor), else: query

    query =
      if schema == UserToken, do: where(query, [r], r.context == "totp_enrollment"), else: query

    query = if lock?, do: lock(query, "FOR UPDATE"), else: query
    Repo.all(query)
  end

  defp rotate_rows({schema, _primary, fields, kind}, rows) do
    Enum.reduce_while(rows, {:ok, 0}, fn row, {:ok, count} ->
      case rotate_row(row, fields, kind) do
        {:ok, false} ->
          {:cont, {:ok, count}}

        {:ok, true} ->
          {:cont, {:ok, count + 1}}

        {:error, field} ->
          {:halt,
           {:error,
            %{
              store: schema.__schema__(:source),
              field: to_string(field),
              reason: :invalid_ciphertext
            }}}
      end
    end)
  end

  defp rotate_row(%Secret{} = row, _fields, :operator) do
    # A key ID alone is not evidence that a row is readable.
    case Secrets.decrypt(row) do
      {:ok, plaintext} -> rotate_operator_row(row, plaintext)
      _ -> {:error, :ciphertext}
    end
  end

  defp rotate_row(row, fields, kind) do
    fields
    |> Enum.reduce_while({:ok, %{}}, &rotate_field(row, &1, kind, &2))
    |> persist_row_rotation(row)
  end

  defp rotate_operator_row(row, plaintext) do
    if row.encryption_key_id == Keyring.current_id() do
      {:ok, false}
    else
      changes = Secrets.encrypt(row.name, row.purpose, plaintext)
      Repo.update!(Ecto.Changeset.change(row, changes))
      {:ok, true}
    end
  end

  defp rotate_field(row, field, kind, {:ok, changes}) do
    bytes = Map.get(row, field)

    case if(bytes, do: reopen(row, field, bytes, kind), else: :absent) do
      :absent -> {:cont, {:ok, changes}}
      {:ok, plaintext} -> update_rotated_field(row, field, bytes, kind, plaintext, changes)
      _ -> {:halt, {:error, field}}
    end
  end

  defp update_rotated_field(row, field, bytes, kind, plaintext, changes) do
    if key_id(row, bytes, kind) == Keyring.current_id(),
      do: {:cont, {:ok, changes}},
      else: {:cont, {:ok, Map.put(changes, field, reseal(row, field, plaintext, kind))}}
  end

  defp persist_row_rotation({:ok, changes}, _row) when map_size(changes) == 0,
    do: {:ok, false}

  defp persist_row_rotation({:ok, changes}, row) do
    Repo.update!(Ecto.Changeset.change(row, changes))
    {:ok, true}
  end

  defp persist_row_rotation(error, _row), do: error

  defp publish_rotated({Secret, _primary, _fields, _kind}, rows) do
    for row <- rows, secret = Repo.get(Secret, row.name), do: Secrets.publish(secret)
    :ok
  end

  defp publish_rotated(_store, _rows), do: :ok

  defp reopen(row, _field, bytes, :mfa), do: MFA.decrypt(bytes, mfa_user_id(row))
  defp reopen(row, field, bytes, :cipher), do: Cipher.open(bytes, context(row, field))
  defp reseal(row, _field, value, :mfa), do: MFA.encrypt(value, mfa_user_id(row))
  defp reseal(row, field, value, :cipher), do: Cipher.seal(value, context(row, field))
  defp key_id(%Secret{} = row, _bytes, :operator), do: row.encryption_key_id || "legacy"
  defp key_id(_row, bytes, :mfa), do: MFA.key_id(bytes)
  defp key_id(_row, bytes, :cipher), do: Cipher.key_id(bytes)
  defp mfa_user_id(%User{id: id}), do: id
  defp mfa_user_id(%UserToken{user_id: id}), do: id
  defp context(%Account{id: id}, :credentials), do: "ixway/codex/account/" <> id
  defp context(%Connection{}, :credential), do: Connection.credential_context()
  defp context(%Run{id: id}, :prompt), do: Run.prompt_context(id)
  defp context(%{id: id}, field), do: id <> ":" <> to_string(field)
  defp last_cursor(_store, []), do: nil

  defp last_cursor({_schema, primary, _fields, _kind}, rows),
    do: rows |> List.last() |> Map.fetch!(primary)
end
