defmodule Ixway.Demo.Observed.Artifacts do
  @moduledoc "Content-addressed private submissions; only an explicit reviewer verdict publishes handoffs."
  alias Ixway.Demo.Observed.{Contracts, Journal}

  @doc "Captures the attempt's deliverables as private objects and journals the candidate for review."
  @spec submit(GenServer.server(), Path.t(), map(), Path.t(), [String.t()]) ::
          {:ok, [map()]} | {:error, term()}
  def submit(journal, private_root, attempt, workspace, paths) do
    with {:ok, records} <- capture(private_root, attempt, workspace, paths) do
      candidate = records |> Enum.filter(&String.starts_with?(&1["path"], "outputs/candidate/"))

      digest =
        if candidate == [], do: attempt["candidate_sha256"], else: candidate_digest(candidate)

      records = Enum.map(records, &Map.put(&1, "candidate_sha256", digest))

      Journal.transaction(journal, fn state ->
        store_submission(state, attempt, records)
      end)
    end
  end

  defp store_submission(state, attempt, records) do
    existing = Map.get(state, "artifacts", [])

    if Enum.any?(existing, &(&1["attempt_id"] == attempt["id"])) do
      {:error, :already_submitted}
    else
      {:ok, {:ok, records}, Map.put(state, "artifacts", existing ++ records)}
    end
  end

  # Deliverable paths pass Contracts.regular_path in the actor workspace before reads; object names
  # are SHA-256 digests under the trusted private root.
  # sobelow_skip ["Traversal.FileModule"]
  defp capture(root, attempt, workspace, paths) do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, acc} ->
      with :ok <- Contracts.regular_path(workspace, path),
           {:ok, %{size: size}} <- File.stat(Path.join(workspace, path)),
           true <- size <= 262_144,
           {:ok, bytes} <- File.read(Path.join(workspace, path)),
           hash = Contracts.sha(bytes),
           private = Path.join([root, "objects", hash]),
           :ok <- durable_copy(private, bytes) do
        row = %{
          "schema_version" => 1,
          "run_id" => attempt["run_id"],
          "job_id" => attempt["job_id"],
          "attempt_id" => attempt["id"],
          "actor_id" => attempt["actor_id"],
          "path" => path,
          "sha256" => hash,
          "bytes" => byte_size(bytes),
          "private_path" => private,
          "created_at" => DateTime.to_iso8601(DateTime.utc_now()),
          "source_sha256" => attempt["source_sha256"],
          "input_artifacts" => attempt["input_artifacts"],
          "candidate_sha256" => attempt["candidate_sha256"],
          "verification" => "submitted"
        }

        {:cont, {:ok, acc ++ [row]}}
      else
        false -> {:halt, {:error, :artifact_too_large}}
        error -> {:halt, error}
      end
    end)
  end

  # The only caller constructs this private CAS path from the trusted operator root and a computed
  # SHA-256 digest; actors cannot mount the object directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp durable_copy(path, bytes) do
    File.mkdir_p!(Path.dirname(path))
    File.chmod!(Path.dirname(path), 0o700)

    case File.read(path) do
      {:ok, ^bytes} ->
        :ok

      {:ok, _} ->
        {:error, :object_collision}

      {:error, :enoent} ->
        publish_object(path, bytes)

      error ->
        error
    end
  end

  # The temporary name is a private CAS sibling with a host-generated UUID; cleanup removes only
  # that owned sibling.
  # sobelow_skip ["Traversal.FileModule"]
  defp publish_object(path, bytes) do
    temporary = path <> ".tmp-" <> Ecto.UUID.generate()

    try do
      with :ok <- write_temporary(temporary, bytes), do: link_object(temporary, path, bytes)
    after
      File.rm(temporary)
    end
  end

  # Only publish_object supplies this private UUID sibling; exclusive creation prevents replacing an
  # existing entry.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_temporary(path, bytes) do
    with {:ok, io} <- :file.open(String.to_charlist(path), [:write, :exclusive, :raw, :binary]) do
      try do
        with :ok <- File.chmod(path, 0o400), :ok <- :file.write(io, bytes), do: :file.sync(io)
      after
        :file.close(io)
      end
    end
  end

  # Both names are private CAS paths constructed by the host; exclusive hard-link publication cannot
  # overwrite a final object.
  # sobelow_skip ["Traversal.FileModule"]
  defp link_object(temporary, path, bytes) do
    # Publish the fsynced inode exclusively; a killed writer leaves only a temp.
    case File.ln(temporary, path) do
      :ok -> :ok
      {:error, :eexist} -> compare_object(path, bytes)
      error -> error
    end
  end

  # Only a host-computed SHA-256 CAS path beneath the trusted private root reaches this comparison.
  # sobelow_skip ["Traversal.FileModule"]
  defp compare_object(path, bytes) do
    case File.read(path) do
      {:ok, ^bytes} -> :ok
      {:ok, _} -> {:error, :object_collision}
      error -> error
    end
  end

  @doc "Identifies the exact set of submitted artifacts covered by a review."
  @spec candidate_digest([map()]) :: String.t()
  def candidate_digest(records) do
    records
    |> Enum.filter(&String.starts_with?(&1["path"], "outputs/candidate/"))
    |> Enum.reverse()
    |> Enum.uniq_by(& &1["path"])
    |> Enum.sort_by(& &1["path"])
    |> Enum.map(&{&1["path"], &1["sha256"]})
    |> :erlang.term_to_binary([:deterministic])
    |> Contracts.sha()
  end

  @doc "Records the review verdict and receipt for one submitted attempt."
  @spec review(GenServer.server(), String.t(), String.t(), map()) :: :ok | {:error, term()}
  def review(journal, attempt_id, verdict, receipt)
      when verdict in ["verified", "needs_revision", "blocked"] and is_map(receipt) do
    Journal.transaction(journal, fn state ->
      attempt = get_in(state, ["attempts", attempt_id])

      cond do
        is_nil(attempt) ->
          {:error, :unknown_attempt}

        attempt["lifecycle"] != "submitted" ->
          {:error, :not_submitted}

        map_size(receipt) == 0 ->
          {:error, :review_evidence_required}

        true ->
          publish_review(state, attempt_id, verdict, receipt)
      end
    end)
  end

  defp publish_review(state, attempt_id, verdict, receipt) do
    records =
      Enum.map(Map.get(state, "artifacts", []), fn record ->
        if record["attempt_id"] == attempt_id,
          do: Map.put(record, "verification", verdict),
          else: record
      end)

    review = %{
      "attempt_id" => attempt_id,
      "verdict" => verdict,
      "receipt" => receipt,
      "at" => DateTime.to_iso8601(DateTime.utc_now())
    }

    state =
      state
      |> Map.put("artifacts", records)
      |> put_in(["attempts", attempt_id, "lifecycle"], verdict)

    state = Map.update(state, "reviews", [review], &(&1 ++ [review]))
    {:ok, :ok, state}
  end

  @doc "Lists only the handoffs released by a reviewer."
  @spec published(GenServer.server()) :: [map()]
  def published(journal),
    do:
      Enum.filter(
        Map.get(Journal.snapshot(journal), "artifacts", []),
        &(&1["verification"] == "verified")
      )
end
