defmodule Ixway.Routing.TariffsTest do
  use Ixway.DataCase, async: false
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Pricing.{PriceRow, Table}
  alias Ixway.Routing.{Config, TariffImport, Tariffs, TariffWorker}

  setup do
    source = %{
      "url" => "https://tariffs.example.test/rates",
      "adapter" => "windows",
      "backend" => "tariff-cloud",
      "models" => %{"local-model" => "remote-model"},
      "freshness_seconds" => 3600
    }

    Settings.put("routing.tariff_sources", %{"contract" => source})

    on_exit(fn ->
      SettingsCache.delete("routing.tariff_sources")
      Table.refresh()
    end)

    %{source: source, now: DateTime.utc_now(:second)}
  end

  test "effective windows, idempotence, freshness and immutable past truth", %{
    source: source,
    now: now
  } do
    body = document(now)
    assert {:ok, id} = Tariffs.ingest("contract", source, body, now)
    assert {:ok, ^id} = Tariffs.ingest("contract", source, body, now)
    assert Repo.aggregate(TariffImport, :count) == 1
    assert Repo.aggregate(PriceRow, :count) == 4
    assert {:ok, peak} = Table.resolve("local-model", "input", now, "tariff-cloud")
    assert Decimal.equal?(peak.usd_per_million, "10")

    assert {:ok, cheap} =
             Table.resolve("local-model", "input", DateTime.add(now, 120), "tariff-cloud")

    assert Decimal.equal?(cheap.usd_per_million, "2")

    assert :unpriced =
             Table.resolve("local-model", "input", DateTime.add(now, 3600), "tariff-cloud")

    changed = put_in(body, ["windows", Access.at(0), "input"], "12")
    assert {:ok, _} = Tariffs.ingest("contract", source, changed, DateTime.add(now, 60))
    assert Decimal.equal?(Repo.get!(PriceRow, peak.row_id).usd_per_million, "10")
    assert Repo.get!(PriceRow, peak.row_id).effective_to == DateTime.add(now, 60)

    assert {:error, :stale_snapshot} =
             Tariffs.ingest("contract", source, body, DateTime.add(now, 30))
  end

  test "malformed, negative, missing and overlapping windows publish nothing", %{
    source: source,
    now: now
  } do
    body = document(now)

    for invalid <- [
          nil,
          %{},
          %{"version" => 1, "windows" => [nil]},
          put_in(body, ["windows", Access.at(0), "input"], "-1"),
          put_in(body, ["windows", Access.at(0), "effective_from"], 123),
          put_in(
            body,
            ["windows", Access.at(0), "effective_from"],
            String.replace(DateTime.to_iso8601(now), "Z", ".500Z")
          ),
          put_in(body, ["windows", Access.at(0), "output"], "NaN"),
          Map.update!(body, "windows", fn rows -> rows ++ rows end)
        ] do
      assert {:error, :invalid_tariff_document} = Tariffs.ingest("contract", source, invalid, now)
    end

    assert Repo.aggregate(PriceRow, :count) == 0
  end

  test "OpenRouter adapter converts per-token strings without inventing future discounts", %{
    source: source,
    now: now
  } do
    source = %{source | "adapter" => "openrouter"}

    body = %{
      "data" => [
        %{
          "id" => "remote-model",
          "pricing" => %{"prompt" => "0.000002", "completion" => "0.000008"}
        }
      ]
    }

    assert {:ok, rows} = Tariffs.normalize(source, body, now)
    assert [input, output] = rows
    assert Decimal.equal?(input.usd_per_million, 2)
    assert Decimal.equal?(output.usd_per_million, 8)
    assert input.effective_to == DateTime.add(now, 3600)
  end

  test "polling fetches automatically and a failed fetch leaves finite last-known facts", %{
    source: source,
    now: now
  } do
    Req.Test.stub(TariffFeed, fn conn -> Req.Test.json(conn, document(now)) end)
    assert [{"contract", {:ok, _}}] = Tariffs.refresh(plug: {Req.Test, TariffFeed})
    count = Repo.aggregate(PriceRow, :count)
    Req.Test.stub(TariffFeed, fn conn -> Plug.Conn.send_resp(conn, 503, "unavailable") end)
    assert [{"contract", {:error, :fetch_failed}}] = Tariffs.refresh(plug: {Req.Test, TariffFeed})
    assert Repo.aggregate(PriceRow, :count) == count
    Settings.put("routing.tariff_sources", %{})
    assert {:error, :source_changed} = Tariffs.ingest("contract", source, document(now), now)
    assert :ok = perform_job(TariffWorker, %{})
  end

  describe "a feed's credential reference" do
    setup %{source: source} do
      on_exit(fn ->
        System.delete_env("IXWAY_TARIFF_TEST_TOKEN")
        System.delete_env("TARIFF_TEST_SECRET_KEY_BASE")
      end)

      %{source: source}
    end

    test "sends its own token variable as the bearer credential", %{source: source, now: now} do
      System.put_env("IXWAY_TARIFF_TEST_TOKEN", "feed-token-a1")

      Settings.put("routing.tariff_sources", %{
        "contract" => Map.put(source, "token_env", "IXWAY_TARIFF_TEST_TOKEN")
      })

      test = self()

      Req.Test.stub(TariffFeed, fn conn ->
        send(test, {:authorization, Plug.Conn.get_req_header(conn, "authorization")})
        Req.Test.json(conn, document(now))
      end)

      assert [{"contract", {:ok, _}}] = Tariffs.refresh(plug: {Req.Test, TariffFeed})
      assert_received {:authorization, ["Bearer feed-token-a1"]}
    end

    test "a stored reference to one of Ixway's own secrets never resolves or leaves the host",
         %{source: source, now: now} do
      previous = System.get_env("SECRET_KEY_BASE")
      System.put_env("SECRET_KEY_BASE", "boot-secret-a1")

      on_exit(fn ->
        if previous,
          do: System.put_env("SECRET_KEY_BASE", previous),
          else: System.delete_env("SECRET_KEY_BASE")
      end)

      # Persisted past validation, as a row stored before the deny-list would be.
      stored = %{"contract" => Map.put(source, "token_env", "SECRET_KEY_BASE")}

      assert {:error, :invalid_value} = Settings.put("routing.tariff_sources", stored)

      Repo.insert!(
        %Ixway.Operator.Setting{key: "routing.tariff_sources", value: %{"value" => stored}},
        on_conflict: [set: [value: %{"value" => stored}]],
        conflict_target: :key
      )

      Settings.refresh_current("routing.tariff_sources", true)

      test = self()

      Req.Test.stub(TariffFeed, fn conn ->
        send(test, {:request, Plug.Conn.get_req_header(conn, "authorization")})
        Req.Test.json(conn, document(now))
      end)

      assert [{"contract", {:error, :credential_unavailable}}] =
               Tariffs.refresh(plug: {Req.Test, TariffFeed})

      refute_received {:request, _}
    end

    test "validation refuses a reserved name with a clear error", %{source: source} do
      for name <- ~w(SECRET_KEY_BASE DATABASE_URL IXWAY_ENCRYPTION_KEYS IXWAY_ADMIN_TOKEN) do
        assert {:error, :invalid_value} =
                 Config.validate(
                   %{"contract" => Map.put(source, "token_env", name)},
                   :tariffs
                 )
      end

      assert {:ok, _} =
               Config.validate(
                 %{"contract" => Map.put(source, "token_env", "IXWAY_TARIFF_FEED_TOKEN")},
                 :tariffs
               )
    end
  end

  defp document(now) do
    %{
      "version" => 1,
      "windows" => [
        window(now, DateTime.add(now, 120), "10"),
        window(DateTime.add(now, 120), DateTime.add(now, 7200), "2")
      ]
    }
  end

  defp window(left, right, rate),
    do: %{
      "model" => "remote-model",
      "effective_from" => DateTime.to_iso8601(left),
      "effective_to" => DateTime.to_iso8601(right),
      "input" => rate,
      "output" => rate
    }
end
