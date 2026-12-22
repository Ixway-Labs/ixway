defmodule Ixway.Demo.Reset do
  @moduledoc """
  Reproduces a verified fictional fixture dataset in a new owned database.

  This is a non-destructive fresh-copy reset, not an in-place reset or database
  deletion. The source's actual name, ownership manifest, current catalog and
  provenance are checked under its ordinary nonwaiting run lock, which stays
  held through the destination import. The normal importer establishes a new
  organization with new account/key credentials and the source's exact clock
  and authored workload. No source credential is read or copied.

  Existing destination databases and artifact files are refused. Complete
  artifacts are published by exclusive hard links from private temporary files
  in each destination directory, so even a late path collision never overwrites a file. Failures
  retain the staging directory and any new database for inspection/recovery.
  """
  alias Ecto.Adapters.Postgres
  alias Ixway.Demo.{Catalog, Safety}
  alias Ixway.Repo

  # Build identity belongs to the compiled module, never mutable application
  # configuration. Reading its persisted metadata keeps the boundary's return
  # contract valid for callers compiled in every environment.
  Module.register_attribute(__MODULE__, :demo_build_env, persist: true)
  @demo_build_env Mix.env()

  @doc "Verifies the source and reproduces the fixture in a new owned database."
  @spec run(keyword(), (list(String.t()) -> term())) :: {:ok, map()} | {:error, term()}
  def run(opts, import_fun) when is_function(import_fun, 1) do
    with :ok <- test_build(),
         {:ok, options} <- options(opts),
         :ok <- target_names(options),
         :ok <- Safety.configure(database: options.source),
         {:ok, _apps} <- Application.ensure_all_started(:ecto_sql) do
      locked_reproduce(options, import_fun)
    end
  end

  defp locked_reproduce(options, import_fun) do
    case Safety.with_run_lock(fn -> reproduce_owned(options, import_fun) end) do
      {:ok, result} -> result
      error -> error
    end
  end

  @doc "Builds a bounded fresh-copy plan; a plan alone does not authorize database operations."
  @spec plan(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def plan(%{database: source} = context, opts) when is_binary(source) do
    with {:ok, options} <- options(opts),
         :ok <- target_names(options),
         true <- context.database == options.source,
         :ok <- specification(context),
         {:ok, credentials, receipt} <- artifact_paths(options),
         :ok <- absent_file(credentials),
         :ok <- absent_file(receipt) do
      {:ok,
       %{
         source: options.source,
         destination: options.destination,
         credentials: credentials,
         receipt: receipt,
         context: context,
         importer_args: arguments(context, options.destination, credentials, receipt)
       }}
    else
      false -> {:error, :source_database_mismatch}
      error -> error
    end
  end

  def plan(_, _), do: {:error, :unsupported_source_manifest}

  # Runtime configuration cannot enable imports in a non-test build.
  defp test_build do
    if __MODULE__.__info__(:attributes)[:demo_build_env] == [:test],
      do: :ok,
      else: {:error, :test_build_required}
  end

  defp options(opts) do
    with {:ok, values} <- Keyword.validate(opts, [:source, :destination, :credentials, :receipt]),
         source when is_binary(source) <- values[:source],
         destination when is_binary(destination) <- values[:destination] do
      {:ok,
       %{
         source: source,
         destination: destination,
         credentials: values[:credentials],
         receipt: values[:receipt]
       }}
    else
      _ -> {:error, :invalid_reset_options}
    end
  end

  defp target_names(%{source: source, destination: destination}) do
    config = Application.get_env(:ixway, Repo, [])

    with :ok <- Safety.validate_target(Keyword.put(config, :database, source)),
         :ok <- Safety.validate_target(Keyword.put(config, :database, destination)),
         false <- source == destination do
      :ok
    else
      true -> {:error, :source_destination_alias}
      error -> error
    end
  end

  defp specification(%{dataset_id: dataset, anchored_at: %DateTime{}, specification: spec})
       when is_map(spec) do
    with true <- dataset == Catalog.dataset_id(),
         true <- spec["catalog_sha256"] == Catalog.fingerprint(),
         true <- Map.keys(spec) -- ~w(days cycles catalog_sha256 profile extraction) == [],
         true <- valid_generation?(spec),
         true <- valid_phases?(spec) do
      :ok
    else
      _ -> {:error, :unsupported_source_manifest}
    end
  end

  defp specification(_), do: {:error, :unsupported_source_manifest}

  defp valid_generation?(spec), do: spec["days"] in 1..90 and spec["cycles"] in 1..10

  defp valid_phases?(spec) do
    spec["profile"] in [nil, "showcase"] and spec["extraction"] in [nil, "fixture-v2"] and
      valid_showcase?(spec)
  end

  defp valid_showcase?(%{"profile" => "showcase"} = spec),
    do: spec["days"] <= 31 and spec["extraction"] == "fixture-v2"

  defp valid_showcase?(_), do: true

  defp artifact_paths(options) do
    credentials =
      options.credentials ||
        Path.join(System.tmp_dir!(), "ixway-demo-#{options.destination}-credentials.json")

    with true <- is_binary(credentials),
         true <- is_nil(options.receipt) or is_binary(options.receipt) do
      credentials = Path.expand(credentials)
      receipt = options.receipt && Path.expand(options.receipt)

      if receipt && same_destination?(credentials, receipt),
        do: {:error, :artifact_path_alias},
        else: {:ok, credentials, receipt}
    else
      _ -> {:error, :invalid_reset_options}
    end
  end

  defp same_destination?(left, right) do
    Path.expand(left) == Path.expand(right) or
      (Path.basename(left) == Path.basename(right) and
         same_directory?(Path.dirname(left), Path.dirname(right)))
  end

  defp same_directory?(left, right) do
    case {File.stat(left), File.stat(right)} do
      {{:ok, a}, {:ok, b}} -> a.inode == b.inode and a.major_device == b.major_device
      _ -> false
    end
  end

  defp absent_file(nil), do: :ok

  defp absent_file(path) do
    case File.lstat(path) do
      {:error, :enoent} -> :ok
      {:ok, _} -> {:error, {:destination_artifact_exists, path}}
      {:error, _} -> {:error, {:destination_artifact_unavailable, path}}
    end
  end

  defp reproduce_owned(options, import_fun) do
    with {:ok, context} <- inspect_source(options.source),
         {:ok, planned} <- plan(context, Map.to_list(options)),
         :ok <- destination_absent(planned.destination),
         {:ok, ^context} <- inspect_source(options.source) do
      reproduce(planned, import_fun)
    else
      {:error, _} = error -> error
      _ -> {:error, :source_manifest_changed}
    end
  end

  defp inspect_source(source) do
    case Ecto.Migrator.with_repo(Repo, fn _ -> read_source(source) end) do
      {:ok, result, _apps} -> result
      _ -> {:error, :source_unavailable}
    end
  rescue
    _ in Postgrex.Error -> {:error, :foreign_source}
  end

  defp read_source(source) do
    with %{rows: [[^source]]} <- Repo.query!("SELECT current_database()"),
         %{rows: [[true]]} <- Repo.query!("SELECT to_regclass('ixway_demo_manifest') IS NOT NULL"),
         %{rows: [[dataset, anchor, spec]]} <-
           Repo.query!(
             "SELECT dataset_id, anchored_at, specification FROM ixway_demo_manifest WHERE singleton"
           ),
         context = %{
           database: source,
           dataset_id: dataset,
           anchored_at: anchor,
           specification: spec
         },
         :ok <- specification(context),
         {:ok, ^context} <-
           Safety.authorize_seed(
             dataset_id: dataset,
             anchored_at: anchor,
             specification: spec,
             existing_only: true
           ) do
      {:ok, context}
    else
      {:error, _} = error -> error
      _ -> {:error, :foreign_source}
    end
  end

  defp destination_absent(destination) do
    config = Application.get_env(:ixway, Repo, []) |> Keyword.put(:database, destination)

    case Postgres.storage_status(config) do
      :down -> :ok
      :up -> {:error, :destination_database_exists}
      _ -> {:error, :destination_unavailable}
    end
  end

  # This offline operator path is reached only after verified source ownership,
  # a held run lock and absent destination artifacts. Staging is a fresh random
  # directory created exclusively under the local temporary root and made 0700
  # before the trusted importer writes either fixed artifact name. No web value
  # supplies these staging paths; failure preserves the private directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp reproduce(planned, import_fun) do
    staging =
      Path.join(
        System.tmp_dir!(),
        "ixway-demo-reset-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
      )

    :ok = File.mkdir(staging)
    :ok = File.chmod(staging, 0o700)
    staged_credentials = Path.join(staging, "credentials.json")
    staged_receipt = Path.join(staging, "receipt.json")

    try do
      import_fun.(
        arguments(planned.context, planned.destination, staged_credentials, staged_receipt)
      )

      receipt = staged_receipt |> File.read!() |> Jason.decode!()

      provenance = %{
        mode: "non_destructive_fresh_copy",
        source_database: planned.source,
        destination_database: planned.destination,
        source_anchor: planned.context.anchored_at,
        source_specification_sha256:
          :crypto.hash(
            :sha256,
            :erlang.term_to_binary(planned.context.specification, [:deterministic])
          )
          |> Base.encode16(case: :lower),
        source_preserved: true,
        source_credentials_copied: false,
        destination_credentials_path:
          if(planned.context.specification["profile"] == "showcase",
            do: planned.credentials,
            else: nil
          )
      }

      receipt = Map.put(receipt, "reset", provenance)
      File.write!(staged_receipt, Jason.encode!(receipt, pretty: true) <> "\n")

      with :ok <- publish_credentials(staged_credentials, planned),
           :ok <- publish(staged_receipt, planned.receipt) do
        File.rm_rf!(staging)
        {:ok, receipt}
      else
        {:error, reason} -> {:error, {:reset_artifact_publish_failed, reason, staging}}
      end
    rescue
      _ -> {:error, {:fresh_copy_failed, staging}}
    catch
      :exit, _ -> {:error, {:fresh_copy_failed, staging}}
    end
  end

  defp publish_credentials(staged, %{
         context: %{specification: %{"profile" => "showcase"}},
         credentials: target
       }),
       do: publish(staged, target)

  defp publish_credentials(_staged, _planned), do: :ok
  defp publish(_staged, nil), do: :ok

  # Target is the explicit local operator artifact destination, checked absent
  # during planning; staged is one of the fixed files in our new 0700 directory.
  # A random exclusive sibling is made 0600 before secret bytes are copied. The
  # final hard link is no-overwrite even if a target appears after preflight;
  # cleanup removes only our random sibling, never an existing target.
  # sobelow_skip ["Traversal.FileModule"]
  defp publish(staged, target) do
    temporary =
      Path.join(
        Path.dirname(target),
        ".ixway-reset-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
      )

    case File.open(temporary, [:write, :exclusive]) do
      {:ok, io} ->
        try do
          with :ok <- File.chmod(temporary, 0o600),
               {:ok, bytes} <- File.read(staged),
               :ok <- IO.binwrite(io, bytes),
               :ok <- File.close(io) do
            File.ln(temporary, target)
          end
        after
          File.close(io)
          File.rm(temporary)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp arguments(context, destination, credentials, receipt) do
    spec = context.specification

    base = [
      "--database",
      destination,
      "--anchor",
      DateTime.to_iso8601(context.anchored_at),
      "--days",
      to_string(spec["days"]),
      "--cycles",
      to_string(spec["cycles"]),
      "--credentials",
      credentials
    ]

    base = if spec["profile"] == "showcase", do: base ++ ["--showcase"], else: base
    base = if spec["extraction"] == "fixture-v2", do: base ++ ["--extract"], else: base
    if receipt, do: base ++ ["--receipt", receipt], else: base
  end
end
