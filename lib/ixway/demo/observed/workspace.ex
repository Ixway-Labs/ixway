defmodule Ixway.Demo.Observed.Workspace do
  @moduledoc "Copies only a job's source inputs and verified immutable handoffs into a fresh area."
  alias Ixway.Demo.Observed.{Contracts, Environment}

  @spec prepare(map(), String.t(), Path.t(), [map()], keyword()) ::
          {:ok, map()} | {:error, term()}
  # The workspace root is trusted host allocation, not an actor path; existing workspaces require
  # explicit resume, and copied relative sources are contract-validated.
  # sobelow_skip ["Traversal.FileModule"]
  @doc "Builds a fresh job workspace from declared sources and verified handoffs."
  def prepare(bundle, job_id, root, artifacts \\ [], opts \\ []) do
    job = Enum.find(bundle.jobs, &(&1["id"] == job_id))

    cond do
      is_nil(job) ->
        {:error, :unknown_job}

      File.exists?(root) and not Keyword.get(opts, :resume, false) ->
        {:error, :workspace_exists}

      true ->
        with :ok <- File.mkdir_p(root),
             :ok <- copy_sources(bundle, job, root, Keyword.get(opts, :resume, false)),
             :ok <- artifact_grants(job_id, artifacts),
             {:ok, handoffs} <- copy_artifacts(artifacts, root, Keyword.get(opts, :resume, false)) do
          build_workspace(bundle, job, job_id, root, artifacts, handoffs)
        end
    end
  end

  # The trusted allocated workspace receives only validated job input paths and role grants from the
  # loaded contract; actors have not started during fresh construction.
  # sobelow_skip ["Traversal.FileModule"]
  defp build_workspace(bundle, job, job_id, root, artifacts, handoffs) do
    File.mkdir_p!(Path.join(root, "outputs"))
    access = bundle.world["role_access"][job["role"]]
    writes = Enum.map(access["write"], &String.trim_trailing(&1, "/"))

    Enum.each(job["inputs"], fn path ->
      if Enum.any?(writes, &(path == &1 or String.starts_with?(path, &1 <> "/"))),
        do: File.chmod!(Path.join(root, path), 0o600)
    end)

    candidate_reads =
      if job_id in ["H06", "H07"] and
           Enum.any?(artifacts, &(&1["path"] == "outputs/candidate/api.py")),
         do: ["harbor/api.py"],
         else: []

    reads = job["inputs"] ++ handoffs ++ candidate_reads
    commands = Map.take(bundle.world["commands"], access["commands"])
    environment = Environment.new(Path.expand(root), reads, writes, commands)

    prompt =
      "Job #{job_id}: #{job["objective"]}\nAcceptance: #{Enum.join(job["acceptance"], "\n")}\n" <>
        "Read inputs: #{Enum.join(job["inputs"] ++ handoffs, ", ")}\n" <>
        "Write deliverables: #{Enum.join(job["deliverables"], ", ")}\n" <>
        "Commands: #{Enum.join(Map.keys(commands), ", ")}. Use actual outputs. Do not invent success."

    {:ok, %{root: Path.expand(root), environment: environment, prompt: prompt, job: job}}
  end

  # Source relative paths pass Contracts.regular_path and bytes must match the immutable bundle
  # source hash before copying.
  # sobelow_skip ["Traversal.FileModule"]
  defp copy_sources(bundle, job, root, resume) do
    Enum.reduce_while(job["inputs"], :ok, fn path, :ok ->
      with :ok <- Contracts.regular_path(bundle.source_root, path),
           {:ok, bytes} <- File.read(Path.join(bundle.source_root, path)),
           true <- Contracts.sha(bytes) == bundle.source_hashes[path],
           :ok <- copy_source(bundle, job, root, path, bytes, resume) do
        {:cont, :ok}
      else
        false -> {:halt, {:error, :source_changed}}
        error -> {:halt, error}
      end
    end)
  end

  defp artifact_grants("H05", artifacts) do
    if Enum.all?(
         artifacts,
         &(&1["job_id"] in ["H01", "H02"] and
             not String.starts_with?(&1["path"], "outputs/candidate/"))
       ),
       do: :ok,
       else: {:error, :qa_independence}
  end

  defp artifact_grants(_, _), do: :ok

  # Private artifact paths are host journal records outside actor mounts; handoff names are
  # safe-path checked and content is hash-verified before copying.
  # sobelow_skip ["Traversal.FileModule"]
  defp copy_artifacts(artifacts, root, resume) do
    Enum.reduce_while(artifacts, {:ok, []}, fn artifact, {:ok, paths} ->
      path = "inputs/#{artifact["job_id"]}/#{artifact["path"]}"

      with true <- artifact["verification"] == "verified",
           true <- Contracts.safe_path?(path),
           {:ok, bytes} <- File.read(artifact["private_path"]),
           true <- Contracts.sha(bytes) == artifact["sha256"],
           :ok <- existing_or_copy(root, path, bytes, resume) do
        {:cont, {:ok, paths ++ [path]}}
      else
        _ -> {:halt, {:error, :invalid_handoff}}
      end
    end)
  end

  defp copy_source(bundle, job, root, path, bytes, true) do
    writes =
      bundle.world["role_access"][job["role"]]["write"]
      |> Enum.map(&String.trim_trailing(&1, "/"))

    if Enum.any?(writes, &(path == &1 or String.starts_with?(path, &1 <> "/"))) do
      Contracts.regular_path(root, path)
    else
      existing_or_copy(root, path, bytes, true)
    end
  end

  defp copy_source(_bundle, _job, root, path, bytes, false), do: copy_bytes(root, path, bytes)

  # Resume reads only Contracts.regular_path-validated workspace files, rejecting traversal and
  # symlink components; immutable bytes must match.
  # sobelow_skip ["Traversal.FileModule"]
  defp existing_or_copy(root, path, bytes, true) do
    with :ok <- Contracts.regular_path(root, path),
         {:ok, actual} <- File.read(Path.join(root, path)) do
      if actual == bytes, do: :ok, else: {:error, :immutable_input_changed}
    end
  end

  defp existing_or_copy(root, path, bytes, false), do: copy_bytes(root, path, bytes)

  # Only validated source paths or safe-path-checked handoff names reach this writer beneath the
  # trusted allocated workspace; creation is exclusive.
  # sobelow_skip ["Traversal.FileModule"]
  defp copy_bytes(root, path, bytes) do
    destination = Path.join(root, path)

    with :ok <- File.mkdir_p(Path.dirname(destination)),
         :ok <- File.write(destination, bytes, [:exclusive]),
         do: File.chmod(destination, 0o400)
  end
end
