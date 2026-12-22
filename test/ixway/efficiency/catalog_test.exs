defmodule Ixway.Efficiency.CatalogTest do
  use Ixway.DataCase, async: true
  alias Ixway.Efficiency.{Catalog, Method, Type}
  alias Ixway.Repo

  @replay "ixway.tool_result_replay"

  # A shipped release is never edited: stored type rows and findings cite
  # these bytes by hash.
  @shipped_manifests %{
    "0.1.0" => "6bcd1c140bf0b8c2e4ac74f0e4f14ffdb959eb29ee2ea579a24fa0abaaf917c9"
  }

  test "every shipped release loads with verified hashes and its declared version" do
    assert Catalog.version() == "0.2.0"
    assert hd(Catalog.releases()) == Catalog.version()

    for release <- Catalog.releases() do
      definitions = Catalog.definitions(release)
      assert length(definitions) == 9
      assert Enum.uniq_by(definitions, & &1["type_id"]) == definitions
    end

    for {release, digest} <- @shipped_manifests do
      bytes = File.read!(Application.app_dir(:ixway, "priv/efficiency/v#{release}/manifest.json"))
      assert :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower) == digest
    end
  end

  test "every definition's evidence_ref resolves to a readable file beside its release" do
    for release <- Catalog.releases(), definition <- Catalog.definitions(release) do
      release_dir = Application.app_dir(:ixway, "priv/efficiency/v#{release}")
      ref = definition["evidence_ref"]

      assert is_binary(ref) and ref != "",
             "#{definition["type_id"]} in #{release} has no evidence_ref"

      path = Path.expand(ref, release_dir)

      assert {:ok, bytes} = File.read(path),
             "#{definition["type_id"]} in #{release}: evidence_ref #{ref} does not resolve"

      assert bytes != ""
    end
  end

  test "0.2.0 changes only the replay definition; the rest carry forward byte for byte" do
    earlier = Map.new(Catalog.definitions("0.1.0"), &{&1["type_id"], &1})

    for definition <- Catalog.definitions() do
      previous = Map.fetch!(earlier, definition["type_id"])

      if definition["type_id"] == @replay do
        assert definition["type_version"] == "0.2.0"
        refute definition["definition_hash"] == previous["definition_hash"]
      else
        assert definition["type_version"] == previous["type_version"]
        assert definition["definition_hash"] == previous["definition_hash"]
      end
    end
  end

  test "the current replay definition recommends shortening at the source, not compaction" do
    replay = Catalog.replay()
    assert replay["type_version"] == "0.2.0"
    [first | _] = replay["recommendations"]
    assert first =~ "Shorten the result at the source"
    assert Enum.any?(replay["recommendations"], &(&1 =~ "Do not remove, trim or compact"))
    assert Enum.any?(replay["tradeoffs"], &(&1 =~ "invalidates the cached prefix"))
    assert replay["verification"] =~ "source-side change"
    refute Enum.any?(replay["recommendations"], &(&1 =~ "history/context assembly"))
  end

  test "a finding's cited version resolves from the release that shipped it" do
    assert Catalog.definition(@replay, nil) == Catalog.replay()
    assert %{"type_version" => "0.2.0", "enabled" => true} = Catalog.definition(@replay, "0.2.0")

    earlier = Catalog.definition(@replay, "0.1.0")
    assert earlier["type_version"] == "0.1.0"
    assert earlier["enabled"] == false
    assert Enum.any?(earlier["recommendations"], &(&1 =~ "history/context assembly"))

    assert %{"enabled" => true} = Catalog.definition("ixway.retry_streak", "0.1.0")
    assert Catalog.definition(@replay, "9.9.9") == nil
  end

  test "each registered method measures the current definition of its type" do
    for method <- Method.all() do
      definition = Catalog.definition(method.type_id())
      assert definition["type_version"] == method.type_version()
      assert definition["enabled"]
    end
  end

  test "persist stores each shipped type version once and keeps earlier versions" do
    assert {:ok, :ok} = Repo.transaction(&Catalog.persist!/0)
    assert {:ok, :ok} = Repo.transaction(&Catalog.persist!/0)

    versions =
      Repo.all(from t in Type, where: t.type_id == ^@replay, select: t.type_version)

    assert Enum.sort(versions) == ["0.1.0", "0.2.0"]
    assert Repo.aggregate(Type, :count) == length(Catalog.shipped())
    assert length(Catalog.shipped()) == 10
  end

  test "a stored row with other bytes for a shipped version rolls back" do
    Repo.insert!(%Type{
      id: Ecto.UUID.generate(),
      type_id: @replay,
      type_version: "0.2.0",
      definition_hash: String.duplicate("0", 64),
      definition: %{}
    })

    assert {:error, :type_version_conflict} = Repo.transaction(&Catalog.persist!/0)
  end
end
