defmodule Ixway.Demo.Observed.Contracts do
  @moduledoc "Validates the versioned authored world before any actor or provider starts."

  @doc "Version recorded by the loaded Lemieux OTP application."
  @spec lemieux_version() :: String.t()
  def lemieux_version, do: :lemieux |> Application.spec(:vsn) |> List.to_string()

  @spec load(Path.t()) :: {:ok, map()} | {:error, term()}
  # This operator API reads the two fixed contract filenames beneath its trusted source root; no
  # actor or HTTP value supplies the root.
  # sobelow_skip ["Traversal.FileModule"]
  @doc "Reads and validates the authored workload and its source files."
  def load(root) do
    with {:ok, world_bytes} <- File.read(Path.join(root, "world.json")),
         {:ok, job_bytes} <- File.read(Path.join(root, "jobs.json")),
         {:ok, world} <- Jason.decode(world_bytes),
         {:ok, packet} <- Jason.decode(job_bytes),
         :ok <- validate(world, packet),
         {:ok, hashes} <- source_hashes(root, world["sources"]) do
      {:ok,
       %{
         world: world,
         jobs: packet["jobs"],
         source_root: Path.expand(root),
         world_sha256: sha(world_bytes),
         jobs_sha256: sha(job_bytes),
         source_hashes: hashes
       }}
    end
  end

  @doc "Checks the world and job packet against their versioned workload contracts."
  @spec validate(term(), term()) :: :ok | {:error, atom()}
  def validate(world, packet) when is_map(world) and is_map(packet) do
    if typed_world?(world) and typed_packet?(packet) do
      validate_typed(world, packet)
    else
      {:error, :invalid_contract_shape}
    end
  end

  def validate(_, _), do: {:error, :invalid_contract_shape}

  defp typed_world?(world) do
    typed_actors?(world["actors"]) and typed_access?(world["role_access"]) and
      string_list?(world["sources"]) and typed_commands?(world["commands"])
  end

  defp typed_actors?(actors),
    do:
      is_map(actors) and Enum.all?(actors, fn {id, role} -> is_binary(id) and is_binary(role) end)

  defp typed_access?(access), do: is_map(access) and Enum.all?(access, &typed_grant?/1)

  defp typed_grant?({role, grant}),
    do:
      is_binary(role) and is_map(grant) and
        Enum.all?(["read", "write", "commands"], &string_list?(grant[&1]))

  defp typed_commands?(commands),
    do:
      is_map(commands) and
        Enum.all?(commands, fn {name, argv} ->
          is_binary(name) and string_list?(argv) and argv != []
        end)

  defp typed_packet?(packet) do
    is_list(packet["jobs"]) and
      Enum.all?(packet["jobs"], fn job ->
        is_map(job) and Enum.all?(["id", "actor_id", "role", "objective"], &is_binary(job[&1])) and
          Enum.all?(
            ["prerequisites", "inputs", "deliverables", "acceptance"],
            &string_list?(job[&1])
          ) and
          (is_nil(job["conditional"]) or is_binary(job["conditional"]))
      end)
  end

  defp string_list?(value), do: is_list(value) and Enum.all?(value, &is_binary/1)

  defp validate_typed(world, packet) do
    jobs = packet["jobs"] || []
    ids = Enum.map(jobs, & &1["id"])

    cond do
      not matching_schema?(world, packet) ->
        {:error, :schema_version}

      not matching_dataset?(world, packet) ->
        {:error, :dataset}

      not fictional_product?(world) ->
        {:error, :fictional_world_required}

      ids != Enum.map(1..11, &("H" <> String.pad_leading(to_string(&1), 2, "0"))) ->
        {:error, :job_ids}

      not Enum.all?(world["sources"] || [], &safe_path?/1) ->
        {:error, :source_path}

      true ->
        validate_jobs(jobs, world, %{})
    end
  end

  defp matching_schema?(world, packet),
    do: world["schema_version"] == 1 and packet["schema_version"] == 1

  defp matching_dataset?(world, packet),
    do:
      world["dataset_id"] == "larkspur-observed-v1" and
        packet["dataset_id"] == world["dataset_id"]

  defp fictional_product?(world),
    do: world["fictional"] == true and world["product_root"] == "harbor"

  @spec validate_jobs([map()], map(), %{String.t() => true}) :: :ok | {:error, atom()}
  defp validate_jobs([], _world, _seen), do: :ok

  defp validate_jobs([job | rest], world, seen) do
    cond do
      world["actors"][job["actor_id"]] != job["role"] ->
        {:error, :actor_role}

      not is_map(world["role_access"][job["role"]]) ->
        {:error, :role_grants}

      not Enum.all?(job["prerequisites"], &Map.has_key?(seen, &1)) ->
        {:error, :job_dag}

      not Enum.all?(job["inputs"], &(&1 in world["sources"])) ->
        {:error, :unlisted_input}

      true ->
        validate_job_paths(job, rest, world, seen)
    end
  end

  @spec validate_job_paths(map(), [map()], map(), %{String.t() => true}) :: :ok | {:error, atom()}
  defp validate_job_paths(job, rest, world, seen) do
    cond do
      not inputs_granted?(job, world) ->
        {:error, :input_outside_role_grant}

      qa_prerequisite_leak?(job) ->
        {:error, :qa_independence}

      not Enum.all?(job["deliverables"], &deliverable_path?/1) ->
        {:error, :deliverable_path}

      qa_input_leak?(job) ->
        {:error, :qa_independence}

      true ->
        validate_jobs(rest, world, Map.put(seen, job["id"], true))
    end
  end

  defp deliverable_path?(path), do: safe_path?(path) and String.starts_with?(path, "outputs/")

  defp inputs_granted?(job, world),
    do:
      Enum.all?(job["inputs"], fn path ->
        Enum.any?(world["role_access"][job["role"]]["read"], &within?(path, &1))
      end)

  defp qa_prerequisite_leak?(job),
    do: job["id"] == "H05" and Enum.any?(job["prerequisites"], &(&1 not in ["H01", "H02"]))

  defp qa_input_leak?(job),
    do:
      job["id"] == "H05" and
        Enum.any?(job["inputs"], &(&1 == "harbor/api.py" or String.contains?(&1, "/tests/")))

  @spec source_hashes(Path.t(), [String.t()]) :: {:ok, map()} | {:error, term()}
  # Every relative source passes regular_path, rejecting traversal and symlink components, before
  # reading beneath the trusted source root.
  # sobelow_skip ["Traversal.FileModule"]
  @doc "Computes content digests for the permitted source files under the workload root."
  def source_hashes(root, sources) do
    Enum.reduce_while(sources, {:ok, %{}}, fn path, {:ok, acc} ->
      with :ok <- regular_path(root, path), {:ok, bytes} <- File.read(Path.join(root, path)) do
        {:cont, {:ok, Map.put(acc, path, sha(bytes))}}
      else
        error -> {:halt, error}
      end
    end)
  end

  @doc "Checks the lexical rules for a relative workload path."
  @spec safe_path?(term()) :: boolean()
  def safe_path?(path) when is_binary(path),
    do:
      path != "" and Path.type(path) == :relative and
        Enum.all?(Path.split(path), &(&1 not in ["..", ".", ""]))

  def safe_path?(_), do: false

  @doc "Verifies that the relative path leads to a regular file without crossing symlinks."
  @spec regular_path(Path.t(), String.t()) :: :ok | {:error, term()}
  def regular_path(root, relative) do
    if safe_path?(relative) do
      result =
        Enum.reduce_while(Path.split(relative), Path.expand(root), fn part, parent ->
          path = Path.join(parent, part)

          regular_component(path)
        end)

      case result do
        {:error, _} = error -> error
        path -> require_regular_file(path)
      end
    else
      {:error, :unsafe_path}
    end
  end

  defp require_regular_file(path),
    do: if(File.regular?(path), do: :ok, else: {:error, :not_regular})

  defp regular_component(path) do
    case File.lstat(path) do
      {:ok, %{type: type}} when type in [:regular, :directory] -> {:cont, path}
      _ -> {:halt, {:error, :unsafe_source}}
    end
  end

  @doc "Checks whether a path lies under an allowed prefix at a component boundary."
  @spec within?(String.t(), String.t()) :: boolean()
  def within?(path, prefix) do
    prefix = String.trim_trailing(prefix, "/")
    path == prefix or String.starts_with?(path, prefix <> "/")
  end

  @doc "Returns the lowercase SHA-256 digest of the supplied bytes."
  @spec sha(iodata()) :: String.t()
  def sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
