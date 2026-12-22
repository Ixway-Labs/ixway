defmodule Mix.Tasks.Test.ParallelTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.Test.Parallel

  setup do
    directory =
      Path.join(
        System.tmp_dir!(),
        "ixway-parallel-guard-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(directory)

    variables =
      ~w(PATH MIX_TEST_DATABASE_PREFIX MIX_TEST_PARTITION MIX_TEST_SERIAL TEMPER_HISTORY_DIR PARALLEL_GUARD_DIRECTORY PARALLEL_GUARD_FAIL)

    original = Map.new(variables, &{&1, System.fetch_env(&1)})

    File.write!(Path.join(directory, "elixir"), """
    #!/bin/sh
    if [ "$3" = test.harness_timing ] || [ "$3" = test.shaping_timing ]; then
      shards="1 2 3 4"
      if [ "$MIX_TEST_SERIAL" = "1" ]; then shards=1; fi
      for shard in $shards; do
        [ -s "$PARALLEL_GUARD_DIRECTORY/$shard.args" ] || exit 8
      done
      printf '%s\\n' "$MIX_TEST_DATABASE_PREFIX" "$MIX_TEST_PARTITION" "$TEMPER_HISTORY_DIR" "$@" > "$PARALLEL_GUARD_DIRECTORY/$3"
      [ "$PARALLEL_GUARD_FAIL" != "$3" ] || exit 9
      [ "$PARALLEL_GUARD_FAIL" != "no-result-$3" ] || exit 0
      if [ "$PARALLEL_GUARD_FAIL" = "empty-$3" ]; then echo 'Result: 0 tests'; else echo 'Result: 1 passed'; fi
      exit 0
    fi
    printf '%s\\n' "$@" > "$PARALLEL_GUARD_DIRECTORY/$MIX_TEST_PARTITION.args"
    printf '%s\\n' "$MIX_TEST_DATABASE_PREFIX" > "$PARALLEL_GUARD_DIRECTORY/$MIX_TEST_PARTITION.prefix"
    if [ -n "$MIX_TEST_COVERAGE_DIR" ]; then
      path="$MIX_TEST_COVERAGE_DIR/$MIX_TEST_PARTITION.coverdata"
      case "$PARALLEL_GUARD_FAIL-$MIX_TEST_PARTITION" in
        missing-2) ;;
        empty-2) : > "$path" ;;
        extra-2) echo extra > "$path.old.coverdata"; echo ok > "$path" ;;
        *) echo ok > "$path" ;;
      esac
    fi
    if [ "$PARALLEL_GUARD_FAIL" = "empty-suite-$MIX_TEST_PARTITION" ]; then
      echo 'Result: 0 tests'
      exit 0
    fi
    if [ "$MIX_TEST_PARTITION" = "$PARALLEL_GUARD_FAIL" ]; then
      echo 'deliberate child failure'
      exit 7
    fi
    [ "$PARALLEL_GUARD_FAIL" != "no-result-$MIX_TEST_PARTITION" ] || exit 0
    echo 'Result: 1 passed'
    if [ "$PARALLEL_GUARD_FAIL" = "unloaded-$MIX_TEST_PARTITION" ]; then
      echo '[warning] Module Example.Strategy: Failed to collect coverage information. Has it been reloaded or unloaded?' >&2
    fi
    """)

    File.chmod!(Path.join(directory, "elixir"), 0o755)
    System.put_env("PATH", directory <> ":" <> System.fetch_env!("PATH"))
    System.delete_env("MIX_TEST_SERIAL")
    System.put_env("PARALLEL_GUARD_DIRECTORY", directory)
    System.put_env("TEMPER_HISTORY_DIR", Path.join(directory, "temper"))
    System.delete_env("PARALLEL_GUARD_FAIL")
    prefix = "ixway_test_guard_#{System.unique_integer([:positive])}_"
    System.put_env("MIX_TEST_DATABASE_PREFIX", prefix)
    # A local focused-test namespace must not become the numeric shard selector.
    System.put_env("MIX_TEST_PARTITION", "_parent")

    on_exit(fn ->
      Enum.each(original, fn
        {name, {:ok, value}} -> System.put_env(name, value)
        {name, :error} -> System.delete_env(name)
      end)

      File.rm_rf!(directory)
    end)

    %{directory: directory, prefix: prefix}
  end

  test "all numeric shards retain the full selection and owned database prefix", ctx do
    output =
      capture_io(fn ->
        Parallel.run(["--seed", "41000", "--warnings-as-errors", "--with-harness-timing"])
      end)

    for index <- 1..4 do
      assert File.read!(Path.join(ctx.directory, "#{index}.prefix")) == ctx.prefix <> "\n"

      args =
        ctx.directory
        |> Path.join("#{index}.args")
        |> File.read!()
        |> String.split("\n", trim: true)

      refute "--name" in args

      assert Enum.take(args, -9) == [
               "mix",
               "test",
               "--exclude",
               "shaping_timing",
               "--partitions",
               "4",
               "--seed",
               "41000",
               "--warnings-as-errors"
             ]
    end

    assert File.read!(Path.join(ctx.directory, "test.shaping_timing")) =~ "shaping-timing"

    assert File.read!(Path.join(ctx.directory, "test.harness_timing"))
           |> String.split("\n", trim: true) ==
             [
               ctx.prefix,
               "1",
               Path.join([ctx.directory, "temper", "harness-timing"]),
               "-S",
               "mix",
               "test.harness_timing",
               "--seed",
               "41000",
               "--warnings-as-errors"
             ]

    assert output =~ "All four partition commands finished"
    refute output =~ "failed"
  end

  test "coverage combines only fresh complete exports and leaves timing uninstrumented", ctx do
    capture_io(fn ->
      directory = Parallel.coverage!(ctx.prefix, ["--with-harness-timing"])

      for index <- 1..4 do
        assert File.read!(Path.join(directory, "#{index}.coverdata")) == "ok\n"
        args = File.read!(Path.join(ctx.directory, "#{index}.args"))
        assert args =~ "--partitions\n4\n--cover\n--seed\n0\n--warnings-as-errors"
      end

      for task <- ~w(test.harness_timing test.shaping_timing) do
        refute File.read!(Path.join(ctx.directory, task)) =~ "--cover"
      end

      System.put_env("MIX_TEST_SERIAL", "1")
      other = Parallel.coverage!(ctx.prefix, ["--seed", "42"])
      refute other == directory
      assert File.ls!(other) == ["1.coverdata"]
      args = File.read!(Path.join(ctx.directory, "1.args"))
      assert args =~ "--export-coverage\n1\n--cover\n--seed\n42"
      refute args =~ "--partitions"
    end)
  end

  test "empty suites, missing data and unexpected exports cannot earn coverage", ctx do
    capture_io(fn ->
      for failure <- ~w(missing empty extra) do
        System.put_env("PARALLEL_GUARD_FAIL", failure)

        assert_raise Mix.Error, ~r/coverage exports/, fn ->
          Parallel.coverage!(ctx.prefix, [])
        end
      end

      # Keep the simulated child output out of the parent VM's summary.
      for {failure, reason} <- [
            {"empty-suite-3", "Result: 0 tests"},
            {"unloaded-3", "Module Example.Strategy: Failed to collect coverage information"}
          ] do
        System.put_env("PARALLEL_GUARD_FAIL", failure)

        errors =
          capture_io(:stderr, fn ->
            assert_raise Mix.Error, ~r/Test partition failed/, fn ->
              Parallel.coverage!(ctx.prefix, [])
            end
          end)

        assert errors =~ "Partition 3 failed"
        assert errors =~ reason
      end

      refute File.exists?(Path.join(ctx.directory, "test.shaping_timing"))

      assert_raise Mix.Error, ~r/focused runs/, fn ->
        Parallel.coverage!(ctx.prefix, ["--only", "regression"])
      end
    end)
  end

  test "a failed child stays failed after every other shard completes and releases its lease",
       ctx do
    System.put_env("PARALLEL_GUARD_FAIL", "2")

    output =
      capture_io(fn ->
        assert_raise Mix.Error, ~r/Test partition failed/, fn ->
          Parallel.run(["--with-harness-timing"])
        end
      end)

    [_, logs] = Regex.run(~r/logs: ([^\n]+)/, output)
    assert File.read!(Path.join(logs, "partition-2.log")) =~ "deliberate child failure"
    for index <- 1..4, do: assert(File.exists?(Path.join(ctx.directory, "#{index}.args")))

    refute File.exists?(Path.join(ctx.directory, "test.harness_timing"))
    System.put_env("PARALLEL_GUARD_FAIL", "test.harness_timing")

    capture_io(fn ->
      assert_raise Mix.Error, ~r/Harness timing failed/, fn ->
        Parallel.run(["--with-harness-timing"])
      end
    end)

    # Both failure paths must release the database lease.
    System.delete_env("PARALLEL_GUARD_FAIL")

    assert capture_io(fn -> Parallel.run([]) end) =~
             "All four partition commands finished"
  end

  test "zero exits before ExUnit reports a result fail the shard and timing gates", ctx do
    System.put_env("PARALLEL_GUARD_FAIL", "no-result-2")

    capture_io(fn ->
      assert_raise Mix.Error, ~r/Test partition failed/, fn ->
        Parallel.run(["--with-harness-timing"])
      end
    end)

    refute File.exists?(Path.join(ctx.directory, "test.harness_timing"))
    System.put_env("PARALLEL_GUARD_FAIL", "no-result-test.harness_timing")

    capture_io(fn ->
      assert_raise Mix.Error, ~r/Harness timing failed/, fn ->
        Parallel.run(["--with-harness-timing"])
      end
    end)
  end

  test "a shaping CPU failure blocks the ordinary run even without harness timing" do
    for failure <- ["test.shaping_timing", "empty-test.shaping_timing"] do
      System.put_env("PARALLEL_GUARD_FAIL", failure)

      capture_io(fn ->
        assert_raise Mix.Error, ~r/Shaping timing failed/, fn -> Parallel.run([]) end
      end)
    end
  end

  test "an existing namespace lease refuses a concurrent run before launching children", ctx do
    identity = "#{System.get_env("PGPORT", "5432")}:#{ctx.prefix}"
    digest = :crypto.hash(:sha256, identity) |> Base.encode16(case: :lower)
    lock = Path.join(System.tmp_dir!(), "ixway-tests-lock-#{String.slice(digest, 0, 16)}")
    File.mkdir!(lock)
    File.write!(Path.join(lock, "owner"), "another invocation")

    try do
      assert_raise Mix.Error, ~r/already leased/, fn -> Parallel.run([]) end
      assert File.read!(Path.join(lock, "owner")) == "another invocation"
      assert Path.wildcard(Path.join(ctx.directory, "*.args")) == []
    after
      File.rm_rf!(lock)
    end
  end
end
