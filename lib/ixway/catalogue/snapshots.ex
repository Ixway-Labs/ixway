defmodule Ixway.Catalogue.Snapshots do
  @moduledoc """
  Imports published LLMDB data between gateway releases. The installation keeps
  the last verified snapshot in Postgres. Peers read its small manifest and load
  the document only when its identity changes. No request fetches a catalogue.
  """
  import Ecto.Query
  alias Ixway.BoundedFile
  alias Ixway.Repo
  alias Ixway.Routing.ControlState
  alias LLMDB.Snapshot
  alias LLMDB.Snapshot.ReleaseStore

  @manifest "llmdb:manifest"
  @document "llmdb:document"

  @doc "Returns metadata for the catalogue loaded on this node."
  @spec active() :: map()
  def active do
    LLMDB.Catalog.ensure_loaded!()
    LLMDB.snapshot().meta
  end

  @doc "Loads the accepted snapshot identifier and generation time from the control store."
  @spec manifest() :: map()
  def manifest, do: (Repo.get(ControlState, @manifest) || %ControlState{}).document

  @doc "Whether this node may reconcile prices against the installation catalogue."
  @spec current?() :: boolean()
  def current? do
    published = manifest()
    meta = active()

    published["id"] == meta.source_snapshot_id or
      not newer?(published["generated_at"], meta.source_generated_at)
  end

  @doc "Fence automatic price writes across rolling deployments inside the price transaction."
  @spec claim_pricing() :: :ok | {:error, term()}
  def claim_pricing do
    meta = active()

    with true <- valid_id?(meta.source_snapshot_id) and current?(),
         {:ok, result} <- ControlState.transact("llmdb:pricing", &price_catalogue(&1, meta)) do
      result
    else
      false -> {:error, :catalogue_unavailable}
      error -> error
    end
  end

  defp price_catalogue(prior, meta) do
    cond do
      newer?(meta.source_generated_at, prior["generated_at"]) ->
        {%{"id" => meta.source_snapshot_id, "generated_at" => meta.source_generated_at}, :ok}

      prior["id"] == meta.source_snapshot_id ->
        {prior, :ok}

      true ->
        {prior, {:error, :older_catalogue}}
    end
  end

  @doc "Check the upstream index, then validate and persist a newer complete snapshot."
  @spec pull(keyword()) :: :ok | {:error, term()}
  def pull(opts \\ []) do
    with {:ok, %{"snapshot_id" => id} = entry} <- ReleaseStore.fetch_latest(opts),
         true <- valid_id?(id) do
      if id == manifest()["id"] do
        :ok
      else
        with_temp(&download(&1, id, entry, opts))
      end
    else
      false -> {:error, :invalid_snapshot_id}
      error -> error
    end
  end

  defp download(dir, id, entry, opts) do
    opts = Keyword.merge(opts, cache_dir: dir, snapshot_index: [entry])
    with {:ok, %{path: path}} <- ReleaseStore.fetch_snapshot(id, opts), do: import_file(path, id)
  end

  @doc false
  @spec import_file(path :: Path.t(), id :: String.t()) :: :ok | {:error, term()}
  def import_file(path, id) do
    # A valid checksum alone does not establish that this installed LLMDB
    # reader can materialize the models. Validate without replacing its store.
    with {:ok, data} <- BoundedFile.read(path, 64 * 1024 * 1024),
         {:ok, %{} = doc} <- Jason.decode(data),
         :ok <- Snapshot.verify(doc),
         {:ok, %{meta: %{source_snapshot_id: ^id} = meta, models: models}}
         when map_size(models) > 0 <-
           LLMDB.Loader.load(snapshot_source: {:file, path}),
         {:ok, _} <-
           ControlState.transact(@manifest, &persist(&1, meta, data)) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :incompatible_snapshot}
    end
  end

  defp persist(old, meta, data) do
    if newer?(meta.source_generated_at, old["generated_at"]) and current_or_newer?(meta, active()) do
      id = meta.source_snapshot_id
      body = %{"snapshot_id" => id, "json" => data}

      Repo.insert!(%ControlState{id: @document, document: body},
        on_conflict: {:replace, [:document, :updated_at]},
        conflict_target: :id
      )

      {%{"id" => id, "generated_at" => meta.source_generated_at}, :published}
    else
      {old, :unchanged}
    end
  end

  @doc "Load the accepted snapshot into this node, preserving a newer bundled catalogue."
  @spec install() :: :ok | {:error, term()}
  def install do
    case manifest() do
      %{"id" => id, "generated_at" => time} ->
        meta = active()

        if id != meta.source_snapshot_id and newer?(time, meta.source_generated_at),
          do: install_document(id),
          else: :ok

      _ ->
        :ok
    end
  end

  defp install_document(id) do
    # Fence a concurrent publication between reading the manifest and the body.
    doc =
      Repo.one(
        from s in ControlState,
          where: s.id == @document and fragment("?->>'snapshot_id' = ?", s.document, ^id),
          select: s.document
      )

    if doc do
      with_temp(&load_document(&1, id, doc))
    else
      {:error, :snapshot_changed}
    end
  end

  # Both the fresh directory and fixed filename are generated locally.
  # sobelow_skip ["Traversal.FileModule"]
  defp load_document(dir, id, doc) do
    path = Path.join(dir, "snapshot.json")

    with :ok <- File.write(path, doc["json"]),
         {:ok, %{meta: %{source_snapshot_id: ^id}}} <- LLMDB.load(snapshot_source: {:file, path}) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :incompatible_snapshot}
    end
  end

  defp valid_id?(id), do: is_binary(id) and Regex.match?(~r/\A[0-9a-f]{64}\z/, id)
  defp current_or_newer?(%{source_snapshot_id: id}, %{source_snapshot_id: id}), do: true

  defp current_or_newer?(candidate, active),
    do: newer?(candidate.source_generated_at, active.source_generated_at)

  defp newer?(timestamp, nil) when is_binary(timestamp),
    do: match?({:ok, _, _}, DateTime.from_iso8601(timestamp))

  defp newer?(timestamp, previous) when is_binary(timestamp) and is_binary(previous) do
    with {:ok, a, _} <- DateTime.from_iso8601(timestamp),
         {:ok, b, _} <- DateTime.from_iso8601(previous),
         do: DateTime.after?(a, b),
         else: (_ -> false)
  end

  defp newer?(_, _), do: false

  # The directory is created exclusively using a locally generated UUID.
  # sobelow_skip ["Traversal.FileModule"]
  defp with_temp(fun) do
    dir = Path.join(System.tmp_dir!(), "ixway-catalogue-" <> Ecto.UUID.generate())

    with :ok <- File.mkdir(dir) do
      try do
        with :ok <- File.chmod(dir, 0o700), do: fun.(dir)
      after
        File.rm_rf!(dir)
      end
    end
  end
end
