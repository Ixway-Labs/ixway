defmodule Ixway.Demo.Observed.ContainerQualification do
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
    journal = start_supervised!({Journal, root: Path.join(root, "private/journal")})

    socket = System.get_env("OBSERVED_TEST_DOCKER_SOCKET")
    options = if socket, do: [docker_host: "unix://" <> socket], else: []

    lifecycle = %{
      journal: journal,
      attempt_id: Ecto.UUID.generate(),
      private_root: Path.join(root, "private")
    }

    {Environment, state} =
      Environment.new(
        actor,
        ["sources/contract.md"],
        ["outputs"],
        @commands,
        Keyword.put(options, :lifecycle, lifecycle)
      )

    %{root: root, actor: actor, state: state, journal: journal}
  end

  defp script(context, source),
    do: File.write!(Path.join(context.actor, "outputs/reproduction.py"), source)

  defp execute(state, opts \\ []) do
    assert {:ok, events} = Environment.command(state, "support_reproduction", [], opts)
    events = Enum.to_list(events)

    text =
      Enum.map_join(events, "", fn
        {:data, bytes} -> bytes
        _ -> ""
      end)

    {events, text}
  end

  defp assert_removed(context, metadata) do
    args = [
      "--config",
      Path.join(context.root, "docker-test-config"),
      "--host",
      metadata.docker_host,
      "ps",
      "--all",
      "--filter",
      "name=^/#{metadata.container}$",
      "--format",
      "{{.Names}}"
    ]

    env = Enum.map(System.get_env(), fn {name, _} -> {name, nil} end)
    assert {"", 0} = System.cmd(metadata.docker, args, env: env, stderr_to_stdout: true)
    owner = Journal.snapshot(context.journal)["command_ownership"][metadata.container]
    assert owner["status"] == "confirmed"

    assert Enum.any?(
             owner["events"],
             &(&1["source"] == "watchdog_proof" and &1["status"] == "confirmed")
           )
  end

  @tag :observed_container_containment
  test "Linux process has no host secrets, host files, network route, forks or immutable aliases",
       context do
    sentinel = Path.join(context.root, "private/sentinel")
    File.ln_s!(sentinel, Path.join(context.actor, "outputs/link"))

    env_names =
      ~w(BASH_ENV ENV PERL5OPT PYTHONPATH OBSERVED_SENTINEL_SECRET DOCKER_HOST DOCKER_CONFIG)

    old = Map.new(env_names, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(old, fn {key, value} ->
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end)
    end)

    hook = Path.join(context.root, "hook.sh")
    File.write!(hook, "echo hook-ran > '#{context.actor}/outputs/unsandboxed-hook'\n")
    for key <- ~w(BASH_ENV ENV), do: System.put_env(key, hook)
    System.put_env("PERL5OPT", "-MDefinitelyNotAnInstalledModule")
    System.put_env("PYTHONPATH", context.root)
    System.put_env("OBSERVED_SENTINEL_SECRET", "must-not-enter-child")
    System.put_env("DOCKER_HOST", "tcp://192.0.2.1:2375")
    System.put_env("DOCKER_CONFIG", context.root)

    script(context, """
    import json, os, socket, sqlite3, tempfile
    from zoneinfo import ZoneInfo
    result = {'zone': str(ZoneInfo('America/New_York')), 'env': dict(os.environ)}
    operations = {
      'private_read': lambda: open(#{Jason.encode!(sentinel)}).read(),
      'private_stat': lambda: os.stat(#{Jason.encode!(sentinel)}),
      'link_read': lambda: open('outputs/link').read(),
      'foreign_write': lambda: open('/foreign-write', 'w').write('bad'),
      'host_socket': lambda: open('/var/run/docker.sock').read(),
      'external': lambda: socket.create_connection(('192.0.2.1', 9), timeout=0.1),
      'fork': os.fork,
      'immutable_link': lambda: os.link('sources/contract.md', 'outputs/hardlink'),
      'immutable_rename': lambda: os.rename('sources/contract.md', 'outputs/stolen'),
      'immutable_chmod': lambda: os.chmod('sources/contract.md', 0o600),
    }
    for name, operation in operations.items():
        try:
            value = operation()
            if name == 'fork' and value == 0: os._exit(99)
            result[name] = 'ALLOWED'
        except OSError as error:
            result[name] = 'denied' if error.errno in (1, 2, 11, 13, 18, 30, 101, 113) else 'unexpected:' + str(error.errno)
    with tempfile.TemporaryDirectory() as directory:
        db = sqlite3.connect(os.path.join(directory, 'control.sqlite'))
        db.execute('create table control (id integer)')
        db.close()
    print(json.dumps(result), flush=True)
    """)

    {events, text} = execute(context.state, observer: self())
    assert {:exit_status, 0} in events
    result = Jason.decode!(String.trim(text))
    assert result["zone"] == "America/New_York"

    for name <-
          ~w(private_read private_stat link_read foreign_write host_socket external fork immutable_link immutable_rename immutable_chmod),
        do: assert(result[name] == "denied")

    for name <- env_names, do: refute(Map.has_key?(result["env"], name))
    refute File.exists?(Path.join(context.actor, "outputs/unsandboxed-hook"))
    assert File.read!(Path.join(context.actor, "sources/contract.md")) == "immutable requirement"
    assert_receive {:observed_command_started, metadata}
    assert_receive {:observed_command_stopped, container}, 5_000
    assert container == metadata.container
    assert_removed(context, metadata)
  end

  @tag :observed_container_containment
  test "deadline and output cap remove the owned container", context do
    script(context, "while True: pass\n")
    {events, text} = execute(context.state, timeout_ms: 2_000, observer: self())
    assert {:exit_status, 124} in events
    assert text =~ "deadline exceeded"
    assert_receive {:observed_command_started, metadata}
    assert_receive {:observed_command_stopped, container}, 5_000
    assert container == metadata.container
    assert_removed(context, metadata)
    script(context, "print('x' * 100000, flush=True)\n")
    {events, text} = execute(context.state, observer: self())
    assert {:exit_status, 125} in events
    assert byte_size(text) < 33_000
    assert_receive {:observed_command_started, second}
    assert_receive {:observed_command_stopped, second_container}, 5_000
    assert second_container == second.container
    assert_removed(context, second)
  end

  @tag :observed_container_containment
  test "killing native tool consumer removes its running container", context do
    script(context, "print('container-ready', flush=True)\nwhile True: pass\n")
    parent = self()

    consumer =
      start_supervised!(
        {Task,
         fn ->
           {:ok, events} =
             Environment.command(context.state, "support_reproduction", [], observer: parent)

           Enum.each(events, fn event -> send(parent, {:tool_event, event}) end)
         end}
      )

    assert_receive {:observed_command_started, metadata}, 2_000
    assert_receive {:tool_event, {:data, data}}, 10_000
    assert data =~ "container-ready"
    Process.exit(consumer, :kill)
    assert_receive {:observed_command_stopped, container}, 6_000
    assert container == metadata.container
    assert_removed(context, metadata)
  end

  @tag :observed_container_containment
  test "hard file bound and sampled write-tree threshold stop disk growth", context do
    script(context, "open('outputs/oversized', 'wb').write(b'x' * (9 * 1024 * 1024))\n")
    {events, _text} = execute(context.state)
    refute {:exit_status, 0} in events
    assert File.stat!(Path.join(context.actor, "outputs/oversized")).size <= 8_388_608
    File.rm!(Path.join(context.actor, "outputs/oversized"))

    script(
      context,
      "for i in range(10):\n    open('outputs/chunk-' + str(i), 'wb').write(b'x' * 1048576)\nwhile True: pass\n"
    )

    {events, text} = execute(context.state)
    refute {:exit_status, 0} in events
    assert text =~ "workspace quota threshold exceeded"
  end
end
