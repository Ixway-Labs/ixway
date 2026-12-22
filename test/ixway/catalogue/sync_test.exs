defmodule Ixway.Catalogue.SyncTest do
  use Ixway.DataCase, async: false

  alias Ixway.Catalogue.{Availability, Cache, Snapshots, Worker}
  alias Ixway.Gateway.{Backend, ModelCatalog, Registry}
  alias Ixway.Operator.{Operation, Operations}
  alias Ixway.Pricing.{Refresh, Seeder, Table}
  alias Ixway.Routing.ControlState

  @connection %{
    id: "catalogue-test",
    provider: :openai,
    dialect: :openai_chat,
    base_url: "https://api.openai.com",
    auth: {:bearer, "fixture"},
    models: ["gpt-4", "gpt-5.3-codex-spark", "provider-private"]
  }

  setup do
    topology = Application.get_env(:ixway, Ixway.Gateway)
    opts = Req.default_options()
    LLMDB.Catalog.ensure_loaded!()
    original = LLMDB.Catalog.get()

    on_exit(fn ->
      LLMDB.Catalog.put!(original.snapshot, original.opts)
      Availability.install(%{})
      Req.default_options(opts)
      Application.put_env(:ixway, Ixway.Gateway, topology)
      Registry.reload()
    end)

    :ok
  end

  test "only a complete authenticated provider list can supersede the hosted selection" do
    configure(@connection)
    assert {:ok, backend} = Registry.backend(@connection.id)
    assert Backend.served_models(backend) == ["gpt-5.3-codex-spark"]
    mock_list(%{"data" => [%{"id" => "provider-private"}, %{"id" => "not-selected"}]})
    job = %Oban.Job{args: %{"backend" => backend.id}}
    assert :ok = Worker.perform(job)
    assert_received {:list, "api.openai.com", "/v1/models", ["Bearer fixture"]}
    assert :ok = Cache.refresh()
    assert {:ok, backend} = Registry.backend(backend.id)
    assert Backend.served_models(backend) == ["provider-private"]
    public_ids = Enum.map(ModelCatalog.entries(), & &1["id"])
    assert "openai:provider-private" in public_ids
    refute "openai:not-selected" in public_ids

    for body <- [%{"data" => [], "has_more" => true}, %{"data" => [%{"bad" => "row"}]}] do
      mock_list(body)
      assert :ok = Worker.perform(job)
      assert :ok = Cache.refresh()
      assert Backend.serves?(elem(Registry.backend(backend.id), 1), "provider-private")
    end

    mock_list(%{"data" => []})
    assert :ok = Worker.perform(job)
    assert :ok = Cache.refresh()
    assert Backend.served_models(elem(Registry.backend(backend.id), 1)) == []

    configure(%{@connection | auth: {:bearer, "replacement"}})
    assert Backend.served_models(elem(Registry.backend(backend.id), 1)) == ["gpt-5.3-codex-spark"]
    custom = Backend.from_config!(%{@connection | base_url: "https://gateway.example"})
    assert Backend.serves?(custom, "provider-private")
  end

  test "a slower provider reply cannot replace a later complete discovery" do
    configure(@connection)
    {:ok, backend} = Registry.backend(@connection.id)
    identity = Availability.identity(backend)
    snapshot = Snapshots.active().source_snapshot_id
    assert {:ok, :recorded} = Availability.record(backend, identity, [], 2, snapshot)

    assert {:ok, :superseded} =
             Availability.record(backend, identity, ["provider-private"], 1, snapshot)

    assert Availability.read()[backend.id]["models"] == []
  end

  @tag :tmp_dir
  test "a verified publication replaces the catalogue, rejects corruption and survives stale imports",
       %{tmp_dir: dir} do
    configure(%{@connection | models: []})
    before = Snapshots.active()
    old_model = "gpt-5.3-codex-spark"
    new_model = "catalogue-sync-generation"
    assert Backend.serves?(elem(Registry.backend(@connection.id), 1), old_model)
    yesterday = DateTime.add(DateTime.utc_now(:second), -86_400)
    old_rate = %{pattern: old_model, usage_type: "input", usd_per_million: Decimal.new(1)}

    assert {:ok, %{inserted: 2}} =
             Seeder.run(
               rows: [old_rate, Map.put(old_rate, :backend_id, @connection.id)],
               now: yesterday
             )

    {:ok, file} = File.read(LLMDB.Snapshot.packaged_path())
    original = Jason.decode!(file)
    provider = original["providers"]["openai"]
    {replaced, others} = Map.pop!(provider["models"], old_model)

    provider =
      Map.put(provider, "models", Map.put(others, new_model, Map.put(replaced, "id", new_model)))

    data = put_in(original["providers"], %{"openai" => provider})
    future = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.to_iso8601()
    data = Map.put(data, "generated_at", future)
    id = LLMDB.Snapshot.snapshot_id(data)
    path = Path.join(dir, "snapshot.json")
    File.write!(path, Jason.encode!(Map.put(data, "snapshot_id", id)))
    assert :ok = Snapshots.import_file(path, id)
    assert %{"id" => ^id} = Snapshots.manifest()
    assert Snapshots.active() == before
    assert :ok = Cache.refresh()
    assert Snapshots.active().source_snapshot_id == id
    serving = elem(Registry.backend(@connection.id), 1)
    assert Backend.serves?(serving, new_model)
    refute Backend.serves?(serving, old_model)
    effective = DateTime.utc_now(:second)
    assert {:ok, %{closed: 2}} = Seeder.run(now: effective)
    assert :unpriced = Table.resolve(old_model, "input", effective, @connection.id)
    assert {:ok, _} = Table.resolve(old_model, "input", yesterday, @connection.id)
    assert :ok = Snapshots.import_file(LLMDB.Snapshot.packaged_path(), before.source_snapshot_id)
    assert Snapshots.manifest()["id"] == id
    File.write!(path, Jason.encode!(Map.put(data, "snapshot_id", String.duplicate("0", 64))))
    assert {:error, _} = Snapshots.import_file(path, id)
    assert Snapshots.active().source_snapshot_id == id
  end

  test "a topology change automatically seeds once and closes only its catalogue rates" do
    config = %{
      @connection
      | provider: :anthropic,
        dialect: :anthropic,
        base_url: "https://api.anthropic.com",
        models: ["claude-sonnet-5-5"]
    }

    configure(config)
    assert :ok = Cache.refresh()
    assert :ok = Refresh.automatic()
    op = Repo.one!(Operation)
    assert :ok = Operations.perform(op.id)
    assert %{status: "succeeded", result: %{"inserted" => n}} = Repo.reload!(op)
    assert n > 0
    assert :ok = Refresh.automatic()
    assert Repo.aggregate(Operation, :count) == 1
    then_time = DateTime.utc_now(:second)
    assert {:ok, _} = Table.resolve("claude-sonnet-5-5", "input", then_time, config.id)

    configure(%{config | models: ["unknown"]})
    assert {:ok, %{closed: ^n}} = Seeder.run(now: DateTime.add(then_time, 1))

    assert :unpriced =
             Table.resolve("claude-sonnet-5-5", "input", DateTime.add(then_time, 2), config.id)

    assert {:ok, _} = Table.resolve("claude-sonnet-5-5", "input", then_time, config.id)
  end

  test "a custom endpoint keeps its models and does not import provider retail prices automatically" do
    configure(%{@connection | base_url: "https://custom.example", models: ["gpt-4"]})
    assert :ok = Refresh.automatic()
    refute Repo.exists?(Operation)
    assert :ok = Worker.perform(%Oban.Job{args: %{"mode" => "pull"}})
    assert Snapshots.manifest() == %{}
  end

  test "the same published content can carry a later build timestamp" do
    meta = Snapshots.active()
    later = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.to_iso8601()

    Repo.insert!(%ControlState{
      id: "llmdb:manifest",
      document: %{"id" => meta.source_snapshot_id, "generated_at" => later}
    })

    assert Snapshots.current?()
    assert :ok = Snapshots.install()
  end

  test "an older gateway cannot reprice after a newer gateway used its bundled catalogue" do
    later = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.to_iso8601()

    Repo.insert!(%ControlState{
      id: "llmdb:pricing",
      document: %{"id" => "another-revision", "generated_at" => later}
    })

    assert Snapshots.current?()
    assert {:error, :older_catalogue} = Snapshots.claim_pricing()
  end

  test "an independent price feed wins over a newer catalogue row and survives delisting" do
    now = DateTime.utc_now(:second)

    row = %{
      backend_id: "provider",
      pattern: "selected",
      usage_type: "input",
      usd_per_million: Decimal.new(7)
    }

    assert {:ok, _} =
             Table.put_rows([
               Map.merge(row, %{
                 provenance: "catalog",
                 source_ref: "tariff:fixture:import",
                 effective_from: now
               })
             ])

    later = DateTime.add(now, 1)

    assert {:ok, %{inserted: 1, closed: 0}} =
             Seeder.run(rows: [%{row | usd_per_million: Decimal.new(3)}], now: later)

    assert {:ok, %{usd_per_million: seven}} =
             Table.resolve("selected", "input", later, "provider")

    assert Decimal.equal?(seven, 7)

    assert {:ok, %{closed: 1}} =
             Seeder.run(models: [{"provider", %{id: "selected"}}], now: DateTime.add(now, 2))

    assert {:ok, %{usd_per_million: remaining}} =
             Table.resolve("selected", "input", DateTime.add(now, 3), "provider")

    assert Decimal.equal?(remaining, 7)
  end

  defp configure(backend) do
    Application.put_env(:ixway, Ixway.Gateway, backends: [backend], aliases: [], baseline: nil)
    Registry.reload()
  end

  defp mock_list(body) do
    owner = self()

    Req.default_options(
      plug: fn conn ->
        send(
          owner,
          {:list, conn.host, conn.request_path, Plug.Conn.get_req_header(conn, "authorization")}
        )

        Req.Test.json(conn, body)
      end
    )
  end
end
