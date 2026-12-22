defmodule Ixway.Demo.ResetTest do
  use ExUnit.Case, async: false
  alias Ixway.Demo.{Catalog, Reset}

  setup do
    directory =
      Path.join(System.tmp_dir!(), "ixway-reset-plan-test-#{System.unique_integer([:positive])}")

    File.mkdir!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)

    context = %{
      database: "ixway_demo_reset_source",
      dataset_id: Catalog.dataset_id(),
      anchored_at: ~U[2026-10-20 08:00:00.000000Z],
      specification: %{
        "days" => 14,
        "cycles" => 2,
        "catalog_sha256" => Catalog.fingerprint(),
        "profile" => "showcase",
        "extraction" => "fixture-v2"
      }
    }

    opts = [
      source: context.database,
      destination: "ixway_demo_reset_new",
      credentials: Path.join(directory, "new-credentials.json"),
      receipt: Path.join(directory, "new-receipt.json")
    ]

    %{context: context, opts: opts, directory: directory}
  end

  test "fresh copy preserves exact authored clock, specification and phase while naming a new organization",
       %{context: context, opts: opts} do
    assert {:ok, planned} = Reset.plan(context, opts)
    assert planned.context == context
    assert planned.source == context.database
    assert planned.destination == "ixway_demo_reset_new"
    assert "2026-10-20T08:00:00.000000Z" in planned.importer_args
    assert "--showcase" in planned.importer_args
    assert "--extract" in planned.importer_args
    refute "--serve" in planned.importer_args
    refute File.exists?(planned.credentials)
    refute File.exists?(planned.receipt)
  end

  test "source identity aliases, ordinary databases, changed catalogs and unsupported profiles refuse",
       %{context: context, opts: opts} do
    assert {:error, :source_destination_alias} =
             Reset.plan(context, Keyword.put(opts, :destination, context.database))

    assert {:error, :not_demo_database} =
             Reset.plan(context, Keyword.put(opts, :destination, "ixway_dev"))

    assert {:error, :source_database_mismatch} =
             Reset.plan(%{context | database: "ixway_demo_different"}, opts)

    assert {:error, :unsupported_source_manifest} =
             Reset.plan(put_in(context.specification["catalog_sha256"], "old-catalog"), opts)

    assert {:error, :unsupported_source_manifest} =
             Reset.plan(put_in(context.specification["profile"], "gateway-rehearsal"), opts)

    assert {:error, :unsupported_source_manifest} =
             Reset.plan(put_in(context.specification["unknown"], "do-not-drop"), opts)

    assert {:error, :unsupported_source_manifest} =
             Reset.plan(%{context | specification: []}, opts)
  end

  test "existing credential or receipt files and symlinks stay untouched", %{
    context: context,
    opts: opts,
    directory: directory
  } do
    for key <- [:credentials, :receipt] do
      path = opts[key]
      File.write!(path, "preserve existing private material")
      assert {:error, {:destination_artifact_exists, ^path}} = Reset.plan(context, opts)
      assert File.read!(path) == "preserve existing private material"
      File.rm!(path)
    end

    target = Path.join(directory, "preserved-target")
    File.write!(target, "preserved")
    File.ln_s!(target, opts[:credentials])
    assert {:error, {:destination_artifact_exists, _}} = Reset.plan(context, opts)
    assert File.read!(target) == "preserved"
  end

  test "artifact aliases and conflicting generated phases cannot be smuggled into a copy", %{
    context: context,
    opts: opts
  } do
    assert {:error, :artifact_path_alias} =
             Reset.plan(context, Keyword.put(opts, :receipt, opts[:credentials]))

    assert {:error, :invalid_reset_options} = Reset.plan(context, Keyword.put(opts, :serve, true))

    assert {:error, :unsupported_source_manifest} =
             Reset.plan(put_in(context.specification["days"], 90), opts)

    assert {:error, :unsupported_source_manifest} =
             Reset.plan(update_in(context.specification, &Map.delete(&1, "extraction")), opts)
  end

  test "a production declaration refuses before invoking the importer", %{opts: opts} do
    previous = Application.fetch_env(:ixway, :deployment)
    Application.put_env(:ixway, :deployment, :production)

    try do
      assert {:error, :production} =
               Reset.run(opts, fn _args -> flunk("production importer must not run") end)

      refute File.exists?(opts[:credentials])
      refute File.exists?(opts[:receipt])
    after
      case previous do
        {:ok, value} -> Application.put_env(:ixway, :deployment, value)
        :error -> Application.delete_env(:ixway, :deployment)
      end
    end
  end

  test "replay sources remain replay rather than silently acquiring accounts or extraction", %{
    context: context,
    opts: opts
  } do
    replay = update_in(context.specification, &Map.drop(&1, ["profile", "extraction"]))
    assert {:ok, planned} = Reset.plan(replay, opts)
    refute "--showcase" in planned.importer_args
    refute "--extract" in planned.importer_args
  end
end
