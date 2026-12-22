# OTP treats SIGTERM as a clean shutdown. An interrupted ExUnit run must
# return a failure even when every test it managed to finish passed.
if match?({:unix, _}, :os.type()), do: :ok = :os.set_signal(:sigterm, :default)

# Mix exposes its include filters before loading this helper. Only the
# distributed suite needs LocalCluster's fixed UDP boot-server port; starting
# it for excluded tests prevents independent local partitions from coexisting.
# When requested, rename the node before the application tree boots.
distributed? =
  Enum.any?(ExUnit.configuration()[:include], fn
    :distributed -> true
    {:distributed, value} -> value not in [false, "false"]
    _filter -> false
  end)

if distributed?, do: :ok = LocalCluster.start()

# `--no-start` skips `app.start`, which is what normally hands the `config
# :logger` settings to the running Logger. Ensure it is running before applying
# the level: earlier tasks in a compound alias can stop it. Configure it before
# booting ixway so boot-time SQL is filtered as well.
Application.ensure_all_started(:logger)
Application.put_env(:logger, :level, :warning)
Logger.configure(level: :warning)

Application.ensure_all_started(:ixway)

# Peer nodes, live services and host timing have their own qualification lanes.
ExUnit.configure(
  exclude: [
    :distributed,
    :jev_live,
    :benchmark,
    :live_provider,
    :packaged_shared_inference,
    :transaction_pool,
    :shared_storage_restore
  ]
)

# Temper trusts provider SHAs as clean. Release qualification checks out a
# candidate, which can differ from GITHUB_SHA, and precommit can rewrite files.
# Record the tree actually under test, including any generated/formatting edits.
if System.get_env("GITHUB_ACTIONS") == "true" do
  {sha, 0} = System.cmd("git", ["rev-parse", "HEAD"])
  {changes, 0} = System.cmd("git", ["status", "--porcelain"])
  System.put_env("TEMPER_SHA", String.trim(sha))
  System.put_env("TEMPER_DIRTY", to_string(String.trim(changes) != ""))
end

ExUnit.start()

# The boot-time principal seed (`Ixway.Org.seed_default_principals/0`) is a
# one-shot Task under the application supervisor that reads the Repo. Let it
# finish before the sandbox goes manual, or it dies with an ownership error
# that is boot noise rather than a finding; no test depends on what it wrote.
case List.keyfind(Supervisor.which_children(Ixway.Supervisor), Ixway.Org.KeySeed, 0) do
  {_id, pid, _type, _modules} when is_pid(pid) ->
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      10_000 -> :ok
    end

  _finished_or_absent ->
    :ok
end

Ecto.Adapters.SQL.Sandbox.mode(Ixway.Repo, :manual)
