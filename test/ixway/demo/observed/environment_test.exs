defmodule Ixway.Demo.Observed.EnvironmentTest do
  use ExUnit.Case, async: false
  alias Ixway.Demo.Observed.{Environment, Journal}

  @commands %{
    "support_reproduction" => ["python3", "outputs/reproduction.py"],
    "harbor_api" => ["python3", "harbor/api.py", "--db", "outputs/harbor.sqlite"]
  }

  setup do
    root = Path.join(System.tmp_dir!(), "observed-containment-#{Ecto.UUID.generate()}")

    for path <- ~w(actor/outputs actor/sources private docker-test-config),
        do: File.mkdir_p!(Path.join(root, path))

    File.write!(Path.join(root, "actor/sources/contract.md"), "immutable requirement")
    File.chmod!(Path.join(root, "actor/sources/contract.md"), 0o400)
    File.write!(Path.join(root, "private/sentinel"), "private sentinel")
    File.write!(Path.join(root, "docker-test-config/config.json"), "{}")
    on_exit(fn -> File.rm_rf!(root) end)
    actor = Path.join(root, "actor")
    docker = Path.join(root, "docker")
    File.write!(docker, "#!/bin/sh\nexit 0\n")
    File.chmod!(docker, 0o700)

    {Environment, state} =
      Environment.new(actor, ["sources/contract.md"], ["outputs"], @commands,
        docker_executable: docker
      )

    %{root: root, actor: actor, state: state, docker: docker}
  end

  test "catalog and missing/invalid runtime fail closed", context do
    for {name, args} <- [
          {"bash", []},
          {"support_reproduction", ["--unexpected"]},
          {"harbor_api", ["seed", "--file", "../private/sentinel"]},
          {"harbor_api", ["create", "--json", String.duplicate("x", 8193)]}
        ] do
      assert {:error, _} = Environment.command(context.state, name, args)
    end

    altered =
      put_in(context.state, [:commands, "support_reproduction"], [
        "python3",
        "-c",
        "print('escape')"
      ])

    assert {:error, _} = Environment.command(altered, "support_reproduction", [])

    assert {:error, _} =
             Environment.command(context.state, "support_reproduction", [],
               runtime_image_file: Path.join(context.root, "missing-image.json")
             )

    assert {:error, _} =
             Environment.command(context.state, "support_reproduction", [],
               image: "python:latest"
             )

    assert {:error, _} =
             Environment.command(context.state, "support_reproduction", [],
               docker_host: "tcp://127.0.0.1:2375"
             )

    assert {:error, :shell_disabled} = Environment.run(context.state, "echo unapproved", [])
  end

  test "launch plan has immutable image, no pulls and only scoped host mounts", context do
    assert {:ok, plan} = Environment.launch_spec(context.state, "support_reproduction", [])
    assert plan.docker == context.docker
    assert Regex.match?(~r/\Asha256:[a-f0-9]{64}\z/, plan.image)

    for flag <-
          ~w(--pull=never --read-only --network=none --cap-drop=ALL --security-opt=no-new-privileges --pids-limit=1 --memory=128m --memory-swap=128m --cpus=0.5 --log-driver=none),
        do: assert(flag in plan.create)

    assert "nofile=64:64" in plan.create
    assert "fsize=8388608:8388608" in plan.create
    assert "/usr/local/bin/python3.11" in plan.create
    assert Enum.take(plan.create, -4) == ["-I", "-S", "-B", "outputs/reproduction.py"]

    mounts =
      plan.create
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.filter(&(hd(&1) == "--mount"))
      |> Enum.map(&List.last/1)

    assert Enum.sort(mounts) ==
             Enum.sort([
               "type=bind,source=#{context.actor},target=/actor,readonly",
               "type=bind,source=#{context.actor}/outputs,target=/actor/outputs"
             ])

    refute Enum.any?(mounts, &String.contains?(&1, ["docker.sock", "/private/sentinel"]))
  end

  test "native file tools deny foreign reads, symlinks and immutable writes", context do
    File.ln_s!(
      Path.join(context.root, "private/sentinel"),
      Path.join(context.actor, "outputs/link")
    )

    assert {:error, :outside_worktree} =
             Environment.read_file(context.state, context.actor, "../private/sentinel")

    assert {:error, :outside_worktree} =
             Environment.read_file(context.state, context.actor, "outputs/link")

    assert {:error, :outside_worktree} =
             Environment.write_file(context.state, context.actor, "sources/contract.md", "edit")
  end

  test "cleanup proof recovery rejects spoofed proof and requires evidence for operator reconciliation",
       context do
    journal = start_supervised!({Journal, root: Path.join(context.root, "private/journal")})
    container = "ixway-observed-" <> String.replace(Ecto.UUID.generate(), "-", "")
    receipt_path = Path.join(context.root, "private/cleanup.json")

    owner = %{
      "container" => container,
      "attempt_id" => "attempt",
      "nonce" => "private-nonce",
      "receipt_path" => receipt_path,
      "status" => "pending",
      "events" => [%{"source" => "registration"}]
    }

    :ok =
      Journal.transaction(journal, fn state ->
        {:ok, :ok, Map.put(state, "command_ownership", %{container => owner})}
      end)

    File.write!(
      receipt_path,
      Jason.encode!(%{
        schema_version: 1,
        container: container,
        nonce: "wrong",
        status: "confirmed"
      })
    )

    assert :ok = Environment.recover_cleanup(journal)
    assert Environment.unresolved?(journal)

    assert {:error, :cleanup_evidence_required} =
             Environment.reconcile(journal, container, :removed, %{"reason" => "checked"})

    assert :ok =
             Environment.reconcile(journal, container, :removed, %{
               "reason" => "operator checked owned container",
               "evidence" => "scoped daemon listing confirms absent"
             })

    refute Environment.unresolved?(journal)
    row = Journal.snapshot(journal)["command_ownership"][container]
    assert length(row["events"]) == 2
    assert hd(row["events"])["source"] == "registration"
    assert List.last(row["events"])["source"] == "operator_reconciliation"

    assert {:error, :unknown_command_owner} =
             Environment.reconcile(journal, "unknown", :removed, %{
               "reason" => "checked",
               "evidence" => "receipt"
             })
  end

  test "only the approved schedule API shapes enter the launch plan", context do
    command = %{
      id: "test",
      account: "demo",
      zone: "UTC",
      local_time: "12:00",
      cadence: "monthly",
      month_day: 14
    }

    for args <- [
          ["init"],
          ["deliveries"],
          ~w(seed --file harbor/sources/schedules.json),
          ["create", "--json", Jason.encode!(command)],
          ~w(run --start 2026-01-01T12:00Z --end 2026-01-02T12:00:00+00:00)
        ] do
      assert {:ok, plan} = Environment.launch_spec(context.state, "harbor_api", args)
      assert Enum.take(plan.create, -length(args)) == args
    end

    for args <- [
          ["create", "--json", "["],
          ["create", "--json", Jason.encode!(%{command | month_day: 32})],
          ["create", "--json", Jason.encode!(Map.put(command, :file, "other"))],
          ~w(run --start today --end tomorrow)
        ] do
      assert {:error, :unavailable_or_unapproved_command} =
               Environment.launch_spec(context.state, "harbor_api", args)
    end
  end

  test "the watchdog relays command output and records confirmed removal in the journal",
       context do
    # Exercise the actual launcher with a private executable. No Docker daemon
    # or image is touched by these lifecycle tests.
    File.write!(context.docker, """
    #!/bin/sh
    case "$5" in
      create) test "$6" = "--name" ;;
      start) printf 'fixture output' ;;
      rm) test "$6" = "--force" ;;
      *) exit 77 ;;
    esac
    """)

    {events, ownership} = command_events(context, "confirmed")
    assert List.last(events) == {:exit_status, 0}
    assert output(events) =~ "fixture output"
    assert ownership["status"] == "confirmed"
    assert Enum.map(ownership["events"], & &1["status"]) == ["pending", "confirmed"]
    assert File.regular?(ownership["receipt_path"])
  end

  test "a command that succeeds but fails cleanup retains an unresolved owner", context do
    File.write!(context.docker, """
    #!/bin/sh
    case "$5" in
      create|start) exit 0 ;;
      rm) exit 1 ;;
      *) exit 77 ;;
    esac
    """)

    {events, ownership} = command_events(context, "unknown")
    assert List.last(events) == {:exit_status, 125}
    assert output(events) =~ "cleanup unconfirmed"
    assert ownership["status"] == "unknown"
    assert List.last(ownership["events"])["source"] == "watchdog_proof"
  end

  defp command_events(context, status) do
    journal = start_supervised!({Journal, root: Path.join(context.root, "private/journal")})

    lifecycle = %{
      private_root: Path.join(context.root, "private"),
      journal: journal,
      attempt_id: "trial"
    }

    assert {:ok, stream} =
             Environment.command(context.state, "support_reproduction", [],
               lifecycle: lifecycle,
               observer: self(),
               docker_host: "unix://" <> Path.join(context.root, "unused.sock")
             )

    events = Enum.to_list(stream)
    assert_receive {:observed_command_started, %{container: id, docker: docker}}, 2_000
    assert docker == context.docker
    assert_receive {:observed_command_cleanup, ^id, ^status}, 2_000
    assert_receive {:observed_command_stopped, ^id}, 2_000
    assert Environment.unresolved?(journal) == (status == "unknown")
    {events, Journal.snapshot(journal)["command_ownership"][id]}
  end

  defp output(events), do: for({:data, bytes} <- events, into: "", do: bytes)

  test "watchdog unknown is retained and only its nonce-bound confirmed proof clears ownership",
       context do
    journal = start_supervised!({Journal, root: Path.join(context.root, "private/journal")})
    receipt_path = Path.join(context.root, "private/cleanup.json")

    owner = %{
      "container" => "owned",
      "attempt_id" => "attempt",
      "nonce" => "nonce",
      "receipt_path" => receipt_path,
      "status" => "pending",
      "events" => []
    }

    :ok =
      Journal.transaction(journal, fn state ->
        {:ok, :ok, Map.put(state, "command_ownership", %{"owned" => owner})}
      end)

    proof = %{schema_version: 1, container: "owned", nonce: "nonce", status: "unknown"}
    File.write!(receipt_path, Jason.encode!(proof))
    Environment.recover_cleanup(journal)
    Environment.recover_cleanup(journal)
    assert Environment.unresolved?(journal)
    assert length(Journal.snapshot(journal)["command_ownership"]["owned"]["events"]) == 1
    File.write!(receipt_path, Jason.encode!(%{proof | status: "confirmed"}))
    Environment.recover_cleanup(journal)
    refute Environment.unresolved?(journal)

    assert Enum.map(
             Journal.snapshot(journal)["command_ownership"]["owned"]["events"],
             & &1["status"]
           ) == ["unknown", "confirmed"]
  end
end
