defmodule Ixway.Demo.Observed.Environment do
  @moduledoc """
  Role-scoped file tools and an immutable Linux container command environment.

  No host/external network, shell, child processes or personal configuration is offered to an
  actor. Only named Python commands execute; the OS denies candidate code access
  outside its copied inputs and runtime libraries. Missing Docker/image fails closed.
  Commands use a pinned Linux Python3.11 image, a hard 8MiB per-file limit and
  a sampled 8MiB writable-tree watchdog threshold; this is not a hard aggregate
  disk quota. The watchdog terminates on quota-scan failures as well as excess.
  """
  @behaviour Lemieux.Environment
  alias Ixway.Demo.Observed.{Contracts, Journal}
  alias Lemieux.Environment.Local

  @doc "Creates the job environment with separate read paths, write paths and command permissions."
  @spec new(Path.t(), [String.t()], [String.t()], map(), keyword()) :: Lemieux.Environment.t()
  def new(root, reads, writes, commands, options \\ []),
    do:
      {__MODULE__,
       %{root: root, reads: reads, writes: writes, commands: commands, options: options}}

  @doc "Records proof-backed removal after an operator reconciles a retained command owner."
  @spec reconcile(GenServer.server(), String.t(), :removed, map()) :: :ok | {:error, term()}
  def reconcile(journal, container, :removed, receipt) when is_map(receipt) do
    if Enum.all?(
         ~w(reason evidence),
         &(is_binary(receipt[&1]) and String.trim(receipt[&1]) != "")
       ) do
      update_cleanup(journal, container, "confirmed", %{
        "source" => "operator_reconciliation",
        "receipt" => receipt
      })
    else
      {:error, :cleanup_evidence_required}
    end
  end

  def reconcile(_, _, _, _), do: {:error, :cleanup_evidence_required}

  @doc "Reads private watchdog proof files after restart; never starts Docker or repeats work."
  @spec recover_cleanup(GenServer.server()) :: :ok
  def recover_cleanup(journal) do
    for {container, row} <- Map.get(Journal.snapshot(journal), "command_ownership", %{}),
        row["status"] != "confirmed" do
      case cleanup_proof(row) do
        {:ok, status, hash} ->
          update_cleanup(journal, container, status, %{
            "source" => "watchdog_proof",
            "sha256" => hash
          })

        _ ->
          :ok
      end
    end

    :ok
  end

  @doc "Checks the journal for containers that still need cleanup evidence."
  @spec unresolved?(GenServer.server()) :: boolean()
  def unresolved?(journal),
    do:
      Journal.snapshot(journal)
      |> Map.get("command_ownership", %{})
      |> Map.values()
      |> Enum.any?(&(&1["status"] != "confirmed"))

  # Receipt paths come from private host ownership records outside actor mounts; container and
  # random nonce must match before evidence is accepted.
  # sobelow_skip ["Traversal.FileModule"]
  defp cleanup_proof(row) do
    with {:ok, bytes} <- File.read(row["receipt_path"]),
         {:ok,
          %{"schema_version" => 1, "container" => container, "nonce" => nonce, "status" => status}} <-
           Jason.decode(bytes),
         true <-
           container == row["container"] and nonce == row["nonce"] and
             status in ["confirmed", "unknown"] do
      {:ok, status, Contracts.sha(bytes)}
    else
      _ -> {:error, :cleanup_proof_missing}
    end
  end

  defp update_cleanup(journal, container, status, evidence) do
    Journal.transaction(journal, fn data ->
      row = get_in(data, ["command_ownership", container])

      if is_nil(row) do
        {:error, :unknown_command_owner}
      else
        merge_cleanup(data, container, row, status, evidence)
      end
    end)
  end

  defp merge_cleanup(data, container, row, status, evidence) do
    event =
      Map.merge(evidence, %{
        "status" => status,
        "at" => DateTime.to_iso8601(DateTime.utc_now())
      })

    events = Map.get(row, "events", [])

    duplicate =
      Enum.any?(events, &(&1["sha256"] != nil and &1["sha256"] == evidence["sha256"]))

    row =
      row
      |> Map.put("status", if(row["status"] == "confirmed", do: "confirmed", else: status))
      |> Map.put("events", if(duplicate, do: events, else: events ++ [event]))

    {:ok, :ok, put_in(data, ["command_ownership", container], row)}
  end

  @impl true
  def credentials(_), do: {:scrub, []}
  @impl true
  def read_file(state, cwd, path) do
    with :ok <- allowed(state, cwd, path, :read),
         {:ok, info} <- File.stat(Path.expand(path, cwd)),
         true <- info.size <= 262_144 do
      Local.read_file(nil, cwd, path)
    else
      false -> {:error, :file_too_large}
      error -> error
    end
  end

  @impl true
  def list_dir(state, cwd, path) do
    with :ok <- allowed(state, cwd, path, :read), do: Local.list_dir(nil, cwd, path)
  end

  @impl true
  def write_file(state, cwd, path, contents) do
    with :ok <- allowed(state, cwd, path, :write),
         true <- IO.iodata_length(contents) <= 131_072,
         true <- size(cwd) + IO.iodata_length(contents) <= 8_388_608 do
      Local.write_file(nil, cwd, path, contents)
    else
      false -> {:error, :workspace_limit}
      error -> error
    end
  end

  @impl true
  def delete_file(state, cwd, path) do
    with :ok <- allowed(state, cwd, path, :write), do: Local.delete_file(nil, cwd, path)
  end

  @impl true
  def run(_state, _command, _opts), do: {:error, :shell_disabled}

  @doc "Checks the requested file operation against workspace and role boundaries."
  @spec allowed(map(), Path.t(), Path.t(), :read | :write) :: :ok | {:error, atom()}
  def allowed(state, cwd, path, operation) do
    expanded = Path.expand(path, cwd)
    relative = Path.relative_to(expanded, state.root)
    prefixes = if operation == :write, do: state.writes, else: state.reads ++ state.writes
    safe = Path.safe_relative(relative, state.root)

    if cwd == state.root and match?({:ok, _}, safe) and no_links?(state.root, relative) and
         Enum.any?(
           prefixes,
           &(relative == &1 or String.starts_with?(relative, &1 <> "/") or
               (&1 == "." and operation == :read))
         ) do
      :ok
    else
      {:error, :outside_worktree}
    end
  end

  defp no_links?(root, relative) do
    relative
    |> Path.split()
    |> Enum.reduce_while(root, fn segment, parent ->
      path = Path.join(parent, segment)

      case File.lstat(path) do
        {:ok, %{type: :symlink}} -> {:halt, false}
        _ -> {:cont, path}
      end
    end) != false
  end

  @catalog %{
    "harbor_init" => ["python3", "harbor/api.py", "--db", "outputs/harbor.sqlite", "init"],
    "harbor_seed" => [
      "python3",
      "harbor/api.py",
      "--db",
      "outputs/harbor.sqlite",
      "seed",
      "--file",
      "harbor/sources/schedules.json"
    ],
    "harbor_deliveries" => [
      "python3",
      "harbor/api.py",
      "--db",
      "outputs/harbor.sqlite",
      "deliveries"
    ],
    "harbor_reported_window" => [
      "python3",
      "harbor/api.py",
      "--db",
      "outputs/harbor.sqlite",
      "run",
      "--start",
      "2026-10-31T00:00Z",
      "--end",
      "2026-11-03T00:00Z"
    ],
    "harbor_controls" => [
      "python3",
      "-m",
      "unittest",
      "discover",
      "-s",
      "harbor/tests",
      "-p",
      "test_*.py"
    ],
    "support_reproduction" => ["python3", "outputs/reproduction.py"],
    "qa_tests" => ["python3", "outputs/qa-tests.py"],
    "harbor_api" => ["python3", "harbor/api.py", "--db", "outputs/harbor.sqlite"]
  }
  @docker_paths ["/Applications/Docker.app/Contents/Resources/bin/docker", "/usr/bin/docker"]
  @cap 32_768

  @doc "Docker-only command stream. Immutable local image, no registry pulls and no host interpreter."
  @spec command(map(), String.t(), [String.t()], keyword()) ::
          {:ok, Enumerable.t()} | {:error, term()}
  def command(state, name, args, opts \\ []) do
    with {:ok, specification} <- launch_spec(state, name, args, opts) do
      {:ok, stream(specification, Keyword.get(opts, :observer))}
    end
  end

  @doc "Builds the fixed containment plan without starting any process. Overrides are trusted host options."
  @spec launch_spec(map(), String.t(), [String.t()], keyword()) :: {:ok, map()} | {:error, term()}
  def launch_spec(state, name, args, opts \\ []) do
    settings = Keyword.merge(Map.get(state, :options, []), opts)

    with true <- is_binary(name) and is_list(args),
         argv when is_list(argv) <- Map.get(@catalog, name),
         ^argv <- Map.get(state.commands, name),
         true <- valid_arguments?(name, args),
         {:ok, image} <- runtime_image(settings),
         {:ok, %{uid: uid, gid: gid, type: :directory}} <- File.stat(state.root),
         {:ok, docker} <- docker_executable(uid, settings),
         {:ok, host} <- docker_host(settings),
         {:ok, writes} <- write_mounts(state),
         timeout when is_integer(timeout) and timeout > 0 and timeout <= 30_000 <-
           Keyword.get(settings, :timeout_ms, 30_000) do
      name = "ixway-observed-" <> String.replace(Ecto.UUID.generate(), "-", "")

      create =
        [
          "create",
          "--name",
          name,
          "--pull=never",
          "--read-only",
          "--network=none",
          "--log-driver=none",
          "--ipc=none",
          "--cap-drop=ALL",
          "--security-opt=no-new-privileges",
          "--pids-limit=1",
          "--memory=128m",
          "--memory-swap=128m",
          "--cpus=0.5",
          "--ulimit",
          "nofile=64:64",
          "--ulimit",
          "fsize=8388608:8388608",
          "--ulimit",
          "core=0:0",
          "--user",
          "#{uid}:#{gid}",
          "--workdir",
          "/actor",
          "--env",
          "TMPDIR=/actor/outputs",
          "--mount",
          "type=bind,source=#{state.root},target=/actor,readonly"
        ] ++
          Enum.flat_map(writes, fn %{source: source, target: target} ->
            ["--mount", "type=bind,source=#{source},target=#{target}"]
          end) ++
          ["--entrypoint", "/usr/local/bin/python3.11", image, "-I", "-S", "-B"] ++
          tl(argv) ++ args

      {:ok,
       %{
         docker: docker,
         host: host,
         image: image,
         container: name,
         create: create,
         root: state.root,
         writes: Enum.map(writes, & &1.source),
         lifecycle: Keyword.get(settings, :lifecycle),
         cleanup_nonce: Ecto.UUID.generate(),
         timeout_ms: timeout
       }}
    else
      _ -> {:error, :unavailable_or_unapproved_command}
    end
  end

  # The image metadata path is trusted constructor configuration, never model command arguments;
  # decoded image IDs must be immutable SHA-256 IDs.
  # sobelow_skip ["Traversal.FileModule"]
  defp runtime_image(settings) do
    image =
      case Keyword.get(settings, :image) do
        nil ->
          default = Application.app_dir(:ixway, "priv/demo/observed/runtime-image.json")

          with {:ok, bytes} <-
                 File.read(Keyword.get(settings, :runtime_image_file, default)),
               {:ok,
                %{
                  "schema_version" => 1,
                  "image_id" => image,
                  "python" => "/usr/local/bin/python3.11"
                }} <- Jason.decode(bytes),
               do: image

        image ->
          image
      end

    if is_binary(image) and Regex.match?(~r/\Asha256:[a-f0-9]{64}\z/, image),
      do: {:ok, image},
      else: {:error, :immutable_runtime_required}
  end

  defp docker_executable(uid, settings) do
    paths =
      case Keyword.get(settings, :docker_executable) do
        nil -> @docker_paths
        path when is_binary(path) -> [path]
        _ -> []
      end

    case Enum.find(paths, &trusted_executable?(&1, uid)) do
      nil -> {:error, :docker_unavailable}
      path -> {:ok, path}
    end
  end

  defp trusted_executable?(path, uid) do
    case File.lstat(path) do
      {:ok, %{type: :regular, uid: owner, mode: mode}} ->
        Path.type(path) == :absolute and owner in [0, uid] and
          Bitwise.band(mode, 0o022) == 0 and Bitwise.band(mode, 0o111) != 0

      _ ->
        false
    end
  end

  defp docker_host(settings) do
    default =
      case :os.type() do
        {:unix, :darwin} -> "unix://" <> Path.join(System.user_home!(), ".docker/run/docker.sock")
        {:unix, :linux} -> "unix:///var/run/docker.sock"
        _ -> nil
      end

    host = Keyword.get(settings, :docker_host, default)

    case host do
      "unix://" <> socket when socket != "" ->
        if Path.type(socket) == :absolute and not String.contains?(socket, [",", <<0>>, "\n"]),
          do: {:ok, host},
          else: {:error, :local_docker_socket_required}

      _ ->
        {:error, :local_docker_socket_required}
    end
  end

  defp write_mounts(state) do
    writes = state.writes |> Enum.map(&String.trim_trailing(&1, "/")) |> Enum.uniq()

    writes =
      Enum.reject(writes, fn path ->
        Enum.any?(writes, &(path != &1 and String.starts_with?(path, &1 <> "/")))
      end)

    Enum.reduce_while(writes, {:ok, []}, fn relative, {:ok, mounts} ->
      source = Path.expand(relative, state.root)

      with :ok <- allowed(state, state.root, relative, :write),
           false <- String.contains?(source, [",", <<0>>, "\n"]),
           {:ok, %{type: type}} when type in [:regular, :directory] <- File.lstat(source) do
        {:cont, {:ok, mounts ++ [%{source: source, target: "/actor/" <> relative}]}}
      else
        _ -> {:halt, {:error, :unsafe_write_mount}}
      end
    end)
  end

  defp valid_arguments?("harbor_api", args) do
    length(args) <= 5 and
      Enum.all?(
        args,
        &(is_binary(&1) and byte_size(&1) <= 8192 and not String.contains?(&1, <<0>>))
      ) and
      Enum.reduce(args, 0, &(byte_size(&1) + &2)) <= 8192 and api_arguments?(args)
  end

  defp valid_arguments?(_name, args), do: args == []
  defp api_arguments?([command]) when command in ["init", "deliveries"], do: true
  defp api_arguments?(["seed", "--file", "harbor/sources/schedules.json"]), do: true

  defp api_arguments?(["create", "--json", value]) do
    case Jason.decode(value) do
      {:ok, body} when is_map(body) ->
        Map.keys(body) -- ~w(id account zone local_time cadence month_day) == [] and
          Enum.all?(
            ~w(id account zone local_time cadence),
            &(is_binary(body[&1]) and byte_size(body[&1]) <= 256)
          ) and
          (is_nil(body["month_day"]) or
             (is_integer(body["month_day"]) and body["month_day"] in 1..31))

      _ ->
        false
    end
  end

  defp api_arguments?(["run", "--start", start, "--end", finish]) do
    Enum.all?(
      [start, finish],
      &Regex.match?(~r/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?::00)?(?:Z|[+-]\d{2}:\d{2})\z/, &1)
    )
  end

  defp api_arguments?(_), do: false

  # Only this fixed host-owned program runs outside the container. Its environment
  # is cleared BEFORE Perl starts, and @INC admits only OS-owned core libraries.
  # Create and start are separate, so cancellation cannot lose the container name
  # while candidate code begins. Every path exits through force-removal by name.
  @watchdog """
  BEGIN {
    # Debian and Ubuntu install core modules such as POSIX under multiarch paths.
    @INC = grep { m{^/(?:System/Library/Perl/|usr/(?:lib|share)/perl|usr/lib/[a-z0-9_]+-linux-gnu/perl(?:/|-base$))} } @INC;
  }
  use strict; use warnings; use POSIX qw(WNOHANG); use IO::Select;
  use File::Find; use JSON::PP;
  my $plan = decode_json(shift @ARGV);
  my $stopping = 0;
  $SIG{TERM} = $SIG{HUP} = $SIG{INT} = sub { $stopping = 1; };
  $SIG{PIPE} = 'IGNORE';
  my @base = ('--config', $plan->{config}, '--host', $plan->{host});
  sub cleanup_receipt {
    my ($status) = @_;
    require IO::Handle;
    my $temporary = $plan->{cleanup_receipt} . '.tmp';
    open(my $receipt, '>', $temporary) or return;
    chmod 0600, $temporary;
    print $receipt encode_json({schema_version => 1, container => $plan->{container}, nonce => $plan->{cleanup_nonce}, status => $status, at_epoch => time()});
    $receipt->flush(); $receipt->sync(); close($receipt);
    rename($temporary, $plan->{cleanup_receipt});
  }
  sub over_quota {
    my $bytes = 0;
    my $nodes = 0;
    local $SIG{__WARN__} = sub { return if $_[0] =~ /No such file or directory/; die "quota scan refused"; };
    eval {
      for my $path (@{$plan->{writes}}) {
        next unless -e $path;
        File::Find::find({no_chdir => 1, follow => 0, wanted => sub {
          die "quota scan cancelled" if $stopping;
          die "workspace entry threshold exceeded" if ++$nodes > 10000;
          if (!lstat($_)) { return if $!{ENOENT}; die "quota stat refused"; }
          $bytes += -s _ if !-l _ && -f _;
        }}, $path);
      }
    };
    return $@ || $bytes > 8388608;
  }
  sub spawn_docker {
    my ($quiet, @arguments) = @_;
    my $child = fork();
    die "watchdog fork refused" unless defined $child;
    if ($child == 0) {
      $SIG{TERM} = $SIG{HUP} = $SIG{INT} = 'DEFAULT';
      open STDIN, '<', '/dev/null' or die "stdin refused";
      if ($quiet) { open STDOUT, '>', '/dev/null' or die "stdout refused"; }
      exec { $plan->{docker} } $plan->{docker}, @base, @arguments;
      die "Docker launch refused";
    }
    return $child;
  }
  my $input = IO::Select->new(\\*STDIN);
  sub await_child {
    my ($child) = @_;
    while (!$stopping) {
      if (over_quota()) { print STDERR "workspace quota threshold exceeded\\n" unless $stopping; $stopping = 1; last; }
      my $done = waitpid($child, WNOHANG);
      if ($done == $child) { my $status = $?; return ($status & 127) ? 128 + ($status & 127) : $status >> 8; }
      if ($input->can_read(0.05)) { my $n = sysread(STDIN, my $buffer, 1); $stopping = 1 unless defined($n) && $n > 0; }
    }
    kill 'KILL', $child;
    waitpid($child, 0);
    return 137;
  }
  sub remove_container {
    my $clean = spawn_docker(1, 'rm', '--force', $plan->{container});
    my $until = time() + 3;
    while (time() <= $until) {
      my $done = waitpid($clean, WNOHANG);
      return $? == 0 if $done == $clean;
      select(undef, undef, undef, 0.05);
    }
    kill 'KILL', $clean; waitpid($clean, 0); return 0;
  }
  my $cleaned = 0;
  END { if (!$cleaned) { my $removed = eval { remove_container(); }; cleanup_receipt($removed ? 'confirmed' : 'unknown'); } }
  my $status = await_child(spawn_docker(1, @{$plan->{create}}));
  if ($status == 0 && !$stopping) { $status = await_child(spawn_docker(0, 'start', '--attach', $plan->{container})); }
  my $removed = remove_container();
  cleanup_receipt($removed ? 'confirmed' : 'unknown');
  $cleaned = 1;
  if (!$removed) { print STDERR "container cleanup unconfirmed: $plan->{container}\\n"; $status = 125; }
  exit $status;
  """

  defp stream(plan, observer) do
    Stream.resource(
      fn ->
        consumer = self()
        tag = make_ref()
        {runner, ref} = spawn_monitor(fn -> launch(consumer, tag, plan, observer) end)
        %{runner: runner, ref: ref, tag: tag}
      end,
      fn state ->
        receive do
          {tag, :done} when tag == state.tag -> {:halt, state}
          {tag, event} when tag == state.tag -> {[event], state}
          {:DOWN, ref, :process, _, _} when ref == state.ref -> {:halt, state}
        end
      end,
      fn state ->
        send(state.runner, {:stop, state.tag})
        Process.demonitor(state.ref, [:flush])
      end
    )
  end

  # The configuration directory is either an operator-private root plus random owned container name
  # or a fresh UUID temporary directory, outside actor mounts.
  # sobelow_skip ["Traversal.FileModule"]
  defp launch(consumer, tag, plan, observer) do
    monitor = Process.monitor(consumer)

    config =
      case plan.lifecycle do
        %{private_root: root} -> Path.join([root, "commands", plan.container])
        _ -> Path.join(System.tmp_dir!(), "ixway-observed-docker-#{Ecto.UUID.generate()}")
      end

    File.mkdir_p!(Path.dirname(config))
    File.mkdir!(config)
    File.chmod!(config, 0o700)
    File.write!(Path.join(config, "config.json"), "{}", [:exclusive])
    File.chmod!(Path.join(config, "config.json"), 0o600)
    receipt_path = Path.join(config, "cleanup.json")

    private =
      plan
      |> Map.drop([:lifecycle])
      |> Map.put(:config, config)
      |> Map.put(:cleanup_receipt, receipt_path)

    owner = command_owner(plan, receipt_path)

    :ok = register_owner(plan.lifecycle, owner)

    env = clean_launcher_environment()

    try do
      port =
        Port.open({:spawn_executable, ~c"/usr/bin/perl"}, [
          :binary,
          :exit_status,
          :use_stdio,
          :stderr_to_stdout,
          args:
            Enum.map(["-f", "-e", @watchdog, "--", Jason.encode!(private)], &String.to_charlist/1),
          cd: String.to_charlist(plan.root),
          env: env
        ])

      {:os_pid, os_pid} = Port.info(port, :os_pid)

      notify_started(observer, plan, os_pid)

      try do
        complete_command(port, os_pid, consumer, monitor, tag, plan, owner, observer)
      after
        close_command(port, observer, plan.container)
      end
    after
      # Scoped private proof/config survives BEAM death or unconfirmed cleanup.
      # Only standalone commands without a journal discard confirmed proof files.
      discard_standalone_proof(plan, owner, config)
    end
  rescue
    _ ->
      send(consumer, {tag, {:data, "[container launch refused]"}})
      send(consumer, {tag, {:exit_status, 126}})
      send(consumer, {tag, :done})
  end

  defp notify_started(observer, plan, os_pid) do
    if is_pid(observer),
      do:
        send(
          observer,
          {:observed_command_started,
           %{
             container: plan.container,
             watchdog_pid: os_pid,
             docker: plan.docker,
             docker_host: plan.host
           }}
        )
  end

  defp close_command(port, observer, container) do
    if Port.info(port), do: Port.close(port)
    if is_pid(observer), do: send(observer, {:observed_command_stopped, container})
  end

  # Only launch supplies its owned random configuration directory; deletion requires a matching
  # nonce-bound confirmed cleanup proof and no durable owner.
  # sobelow_skip ["Traversal.FileModule"]
  defp discard_standalone_proof(plan, owner, config) do
    if is_nil(plan.lifecycle) and match?({:ok, "confirmed", _}, cleanup_proof(owner)),
      do: File.rm_rf(config)
  end

  defp complete_command(port, os_pid, consumer, monitor, tag, plan, owner, observer) do
    result =
      collect(
        port,
        os_pid,
        consumer,
        monitor,
        tag,
        System.monotonic_time(:millisecond) + plan.timeout_ms,
        0
      )

    {status, message} = command_outcome(result, port, os_pid)

    cleanup = record_cleanup_proof(plan, owner)

    if cleanup == "unknown",
      do: send(consumer, {tag, {:data, "\n[container cleanup unconfirmed: #{plan.container}]"}})

    if message, do: send(consumer, {tag, {:data, message}})
    send(consumer, {tag, {:exit_status, if(cleanup == "confirmed", do: status, else: 125)}})
    send(consumer, {tag, :done})

    if is_pid(observer),
      do: send(observer, {:observed_command_cleanup, plan.container, cleanup})
  end

  defp command_outcome(result, port, os_pid) do
    case result do
      {:exited, status} ->
        {status, nil}

      {:terminate, status, message} ->
        terminate_command(port, os_pid)
        {status, message}

      :cancelled ->
        terminate_command(port, os_pid)
        {137, nil}
    end
  end

  defp record_cleanup_proof(plan, owner) do
    case cleanup_proof(owner) do
      {:ok, proof_status, hash} ->
        record_owner_result(plan.lifecycle, owner, proof_status, %{
          "source" => "watchdog_proof",
          "sha256" => hash
        })

        proof_status

      _ ->
        record_owner_result(plan.lifecycle, owner, "unknown", %{
          "source" => "watchdog_proof_missing"
        })

        "unknown"
    end
  end

  defp clean_launcher_environment do
    Map.merge(Map.new(System.get_env(), fn {key, _} -> {key, false} end), %{
      "PATH" => "/usr/bin:/bin",
      "LANG" => "en_US.UTF-8"
    })
    |> Enum.map(fn {key, value} ->
      {String.to_charlist(key), if(value == false, do: false, else: String.to_charlist(value))}
    end)
  end

  defp command_owner(plan, receipt_path) do
    %{
      "container" => plan.container,
      "nonce" => plan.cleanup_nonce,
      "receipt_path" => receipt_path,
      "docker" => plan.docker,
      "docker_host" => plan.host,
      "image" => plan.image,
      "status" => "pending",
      "attempt_id" => if(plan.lifecycle, do: plan.lifecycle.attempt_id, else: nil),
      "native_session_id" =>
        if(plan.lifecycle, do: Map.get(plan.lifecycle, :session_id), else: nil),
      "run_id" => if(plan.lifecycle, do: Map.get(plan.lifecycle, :run_id), else: nil),
      "argv" => plan.create,
      "events" => [
        %{
          "source" => "registration",
          "status" => "pending",
          "at" => DateTime.to_iso8601(DateTime.utc_now())
        }
      ]
    }
  end

  defp register_owner(nil, _owner), do: :ok

  defp register_owner(%{journal: journal}, owner) do
    Journal.transaction(journal, fn data ->
      owners = Map.get(data, "command_ownership", %{})

      if Map.has_key?(owners, owner["container"]),
        do: {:error, :command_owner_exists},
        else:
          {:ok, :ok,
           Map.put(data, "command_ownership", Map.put(owners, owner["container"], owner))}
    end)
  end

  defp record_owner_result(nil, _owner, _status, _evidence), do: :ok

  defp record_owner_result(%{journal: journal}, owner, status, evidence),
    do: update_cleanup(journal, owner["container"], status, evidence)

  defp collect(port, os_pid, consumer, monitor, tag, deadline, bytes) do
    receive do
      {^port, {:data, data}} ->
        available = max(@cap - bytes, 0)
        output = binary_part(data, 0, min(byte_size(data), available))
        if output != "", do: send(consumer, {tag, {:data, output}})

        if byte_size(data) > available do
          {:terminate, 125, "\n[output limit exceeded]"}
        else
          collect(port, os_pid, consumer, monitor, tag, deadline, bytes + byte_size(data))
        end

      {^port, {:exit_status, status}} ->
        {:exited, status}

      {:DOWN, ^monitor, :process, ^consumer, _} ->
        :cancelled

      {:stop, ^tag} ->
        :cancelled
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        {:terminate, 124, "\n[command deadline exceeded]"}
    end
  end

  defp terminate_command(port, os_pid) do
    System.cmd("/bin/kill", ["-TERM", Integer.to_string(os_pid)],
      stderr_to_stdout: true,
      env: Enum.map(System.get_env(), fn {key, _} -> {key, nil} end)
    )

    receive do
      {^port, {:exit_status, _status}} -> :ok
    after
      5_000 -> :cleanup_unconfirmed
    end
  end

  defp size(root) do
    root
    |> Path.join("**/*")
    |> Path.wildcard(match_dot: true)
    |> Enum.reduce(0, fn path, total ->
      case File.lstat(path) do
        {:ok, %{type: :regular, size: bytes}} -> total + bytes
        _ -> total
      end
    end)
  end
end
