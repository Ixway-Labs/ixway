# Bootstrap the separately locked measurement tool. Product deps and releases stay independent.
Mix.install([{:benchee, "== 1.5.1"}], lockfile: Path.join(__DIR__, "engine.lock"))
paths = Enum.map([:benchee, :deep_merge, :statistex], &Application.app_dir(&1, "ebin"))
File.write!(System.fetch_env!("LOCAL_BENCH_PATHS"), Enum.join(paths, "\n"))
