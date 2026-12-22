defmodule Mix.Tasks.Ixway.DemoTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Ixway.Demo

  test "fresh-copy materialization refuses planning and serving before any database work" do
    assert_raise Mix.Error, ~r/finite import/, fn -> Demo.run_fresh(["--dry-run"]) end

    assert_raise Mix.Error, ~r/finite import/, fn ->
      Demo.run_fresh(["--serve", "--database", "ixway_demo_fresh_test"])
    end
  end

  test "requires an explicit database unless planning and bounds generation" do
    assert_raise Mix.Error, ~r/--database/, fn -> Demo.options!([]) end
    assert_raise Mix.Error, ~r/--days/, fn -> Demo.options!(["--dry-run", "--days", "0"]) end
    assert_raise Mix.Error, ~r/--cycles/, fn -> Demo.options!(["--dry-run", "--cycles", "11"]) end
    assert_raise Mix.Error, ~r/positional/, fn -> Demo.options!(["--dry-run", "oops"]) end

    assert_raise OptionParser.ParseError, fn ->
      Demo.options!(["--dry-run", "--reset"])
    end
  end

  @tag :tmp_dir
  test "receipt cannot overwrite explicit or default credentials before preparation", %{
    tmp_dir: directory
  } do
    credentials_directory = Path.join(directory, "credentials")
    receipt_directory = Path.join(directory, "receipt-alias")
    File.mkdir!(credentials_directory)
    File.ln_s!(credentials_directory, receipt_directory)
    credentials = Path.join(credentials_directory, "demo-keys.json")
    receipt = Path.join(receipt_directory, "demo-keys.json")
    refute File.exists?(credentials)

    assert_raise Mix.Error, ~r/private credential file/, fn ->
      Demo.options!([
        "--showcase",
        "--database",
        "ixway_demo_test",
        "--credentials",
        credentials,
        "--receipt",
        receipt
      ])
    end

    path = Path.join(System.tmp_dir!(), "ixway-demo-ixway_demo_test-credentials.json")

    assert_raise Mix.Error, ~r/private credential file/, fn ->
      Demo.options!(["--showcase", "--database", "ixway_demo_test", "--receipt", path])
    end
  end

  test "serving requires showcase preparation and a bounded loopback port" do
    opts = Demo.options!(["--serve", "--database", "ixway_demo_test", "--port", "4018"])
    assert opts[:showcase] and opts[:extract]

    assert_raise Mix.Error, ~r/--port/, fn ->
      Demo.options!(["--dry-run", "--serve", "--port", "80"])
    end

    assert_raise Mix.Error, ~r/--serve/, fn -> Demo.options!(["--dry-run", "--port", "4018"]) end

    assert_raise Mix.Error, ~r/31 days/, fn ->
      Demo.options!(["--dry-run", "--showcase", "--days", "32"])
    end

    assert Demo.options!(["--dry-run", "--days", "90"])[:days] == 90
  end

  test "fresh dry-run uses the settled UTC midnight clock" do
    path = Path.join(System.tmp_dir!(), "demo-clock-#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(path) end)
    Demo.run(["--dry-run", "--receipt", path])
    report = path |> File.read!() |> Jason.decode!()
    assert report["anchored_at"] == Date.to_iso8601(Date.utc_today()) <> "T00:00:00Z"
  end

  test "preserves an explicit UTC anchor and does not invent one on resume" do
    assert Demo.options!(["--database", "ixway_demo_example"])[:anchor] == nil

    assert Demo.options!(["--dry-run", "--anchor", "2026-10-19T00:00:00Z"])[:anchor] ==
             ~U[2026-10-19 00:00:00Z]

    assert_raise Mix.Error, ~r/UTC instant/, fn ->
      Demo.options!(["--dry-run", "--anchor", "tomorrow"])
    end

    assert_raise Mix.Error, ~r/UTC instant/, fn ->
      Demo.options!(["--dry-run", "--anchor", "2026-10-19T00:00:00-06:00"])
    end
  end

  test "rejects an explicit window without working hours before database preparation" do
    assert_raise ArgumentError, fn ->
      Demo.options!([
        "--database",
        "ixway_demo_weekend",
        "--days",
        "1",
        "--anchor",
        "2026-10-19T00:00:00Z"
      ])
    end
  end
end
