defmodule Ixway.Observe.NetworkTargets.Programs do
  @moduledoc """
  The destinations one shell command states, by program.

  Each reader knows its program's option grammar well enough to tell a URL
  or `[user@]host` from an option's value, and returns targets without
  `executed_by` (the caller knows who ran the shell). Confidence is
  `parsed` for a destination read from the command, `implied` for a
  program's conventional host (`npm install` reaches `registry.npmjs.org`
  unless configured otherwise; `kubectl` reaches a cluster the command
  does not name), and `dynamic` for one built from variables.

  An unknown program, or a subcommand that stays on the machine
  (`git status`, `npm run test`, `kubectl config view`), states nothing.
  """

  alias Ixway.Observe.NetworkTargets.{Address, Options}

  @typedoc "A destination before its executor is known."
  @type target :: %{
          category: String.t(),
          host: String.t() | nil,
          port: pos_integer() | nil,
          scheme: String.t() | nil,
          via: String.t(),
          confidence: String.t()
        }

  # -- option grammars -------------------------------------------------

  @curl %{
    long:
      ~w(--header --data --data-raw --data-binary --data-urlencode --data-ascii --json
             --form --form-string --output --request --user --user-agent --referer --cookie
             --cookie-jar --write-out --max-time --connect-timeout --upload-file --proxy
             --proxy-user --resolve --connect-to --config --range --cert --key --cacert --capath
             --retry --retry-delay --retry-max-time --limit-rate --time-cond --max-filesize
             --interface --dns-servers --oauth2-bearer --variable --url-query --continue-at
             --aws-sigv4 --unix-socket --abstract-unix-socket --quote --output-dir --ciphers
             --proxy-header --noproxy --local-port --keepalive-time --mail-from --mail-rcpt
             --cert-type --key-type --pass --request-target --trace --trace-ascii --stderr
             --socks5 --socks4 --socks5-hostname --preproxy --telnet-option --url --expect100-timeout),
    short: "HdFoXuAebcwmTxUKrEYyzCQPt"
  }

  @wget %{
    long: ~w(--output-document --output-file --append-output --directory-prefix --user-agent
             --header --post-data --post-file --body-data --body-file --method --execute --tries
             --timeout --wait --user --password --http-user --http-password --input-file --base
             --load-cookies --save-cookies --quota --level --accept --reject --domains --referer
             --limit-rate --bind-address --ca-certificate --certificate --private-key),
    short: "OoaPUetTwiBQlARDXI"
  }

  @httpie %{
    long: ~w(--auth --auth-type --session --session-read-only --verify --cert --cert-key
             --output --print --pretty --style --timeout --proxy --format-options
             --max-redirects --default-scheme --ssl --ciphers --boundary --raw),
    short: "aAopsb"
  }

  @ssh %{long: [], short: "BbcDEeFIiJLlmOopQRSWw"}
  @scp %{long: [], short: "cFiJloPSX"}
  @sftp %{long: [], short: "BbcDFiJloPRSs"}

  @rsync %{
    long: ~w(--exclude --include --exclude-from --include-from --files-from --rsh --rsync-path
             --filter --log-file --password-file --port --bwlimit --chmod --compare-dest
             --link-dest --copy-dest --backup-dir --suffix --timeout --partial-dir --temp-dir
             --max-size --min-size --out-format --chown --usermap --groupmap --remote-option),
    short: "efMTB"
  }

  @git_global %{long: ~w(--git-dir --work-tree --namespace --exec-path), short: "Cc"}

  @git_sub %{
    long: ~w(--branch --origin --depth --reference --reference-if-able --separate-git-dir
             --config --filter --jobs --template --upload-pack --receive-pack --shallow-since
             --shallow-exclude --bundle-uri --push-option --negotiation-tip --refmap
             --server-option --recurse-submodules-default --deepen),
    short: "bocjuo"
  }

  @registry %{
    long: ~w(--registry --index-url --extra-index-url --index --default-index --find-links
             --prefix --cwd --dir --filter --workspace --tag --otp --access --python
             --target --requirement --constraint --cache-dir --root --features --version
             --platform --arch --os --upgrade-package),
    short: "ifrcCpw"
  }

  @docker %{
    long: ~w(--platform --username --password --context --host --config --log-level),
    short: "upHc"
  }

  @db %{
    long: ~w(--host --port --username --user --dbname --database --file --command --set
             --variable --uri --password --socket --format --output --jobs --schema --table),
    short: "hpUudfcvPSoFjnt"
  }

  @nc %{long: [], short: "psqwxXiecO"}
  @ping %{long: [], short: "ciWwstIlmpQSMF"}
  @probe %{long: [], short: "fmpqwsigNzcItWR"}
  @dig %{long: [], short: "ptcqxbfky"}

  # -- dispatch ----------------------------------------------------------

  @http ~w(curl wget http https xh xhs httpie curlie)
  @remote_shell ~w(ssh mosh autossh)
  @transfer ~w(scp sftp rsync)
  @db_clients ~w(psql pg_dump pg_dumpall pg_restore pg_isready createdb dropdb
                 mysql mysqldump mysqladmin mariadb redis-cli valkey-cli mongosh mongo
                 mongodump mongorestore clickhouse-client)
  @probes ~w(ping ping6 traceroute traceroute6 tracepath mtr nc ncat netcat telnet dig nslookup host)
  @cloud ~w(kubectl helm aws gcloud gsutil bq az doctl fly flyctl vercel netlify heroku
            wrangler terraform tofu pulumi oc eksctl)
  @containers ~w(docker podman nerdctl)
  @powershell_http ~w(invoke-webrequest invoke-restmethod iwr irm)

  @doc "The programs whose commands this module reads (for a cheap pre-check)."
  @spec programs() :: [String.t()]
  def programs do
    @http ++
      @remote_shell ++
      @transfer ++
      @db_clients ++
      @probes ++
      @cloud ++
      @containers ++
      ~w(git gh glab npm pnpm yarn bun npx bunx pnpx pip pip3 pipx uv uvx poetry conda
         mamba cargo go gem bundle composer mix brew apt apt-get dnf yum apk open xdg-open
         python python3 Invoke-WebRequest Invoke-RestMethod iwr irm)
  end

  @doc "The targets one argv states."
  @spec targets(argv :: [String.t()]) :: [target()]
  def targets([program | args]) do
    name = program |> Path.basename() |> String.replace_suffix(".exe", "")
    if Address.dynamic?(name), do: [], else: read(name, args)
  end

  def targets([]), do: []

  defp read(name, args) when name in @http, do: http(name, args)
  defp read(name, args) when name in @remote_shell, do: remote_shell(name, args)
  defp read(name, args) when name in @transfer, do: transfer(name, args)
  defp read(name, args) when name in @db_clients, do: database(name, args)
  defp read(name, args) when name in @probes, do: probe(name, args)
  defp read(name, args) when name in @cloud, do: cloud(name, args)
  defp read(name, args) when name in @containers, do: container(name, args)
  defp read("git", args), do: git(args)
  defp read(name, args) when name in ~w(gh glab), do: forge(name, args)
  defp read(name, args) when name in ~w(open xdg-open), do: browser(name, args)
  defp read(name, ["-m", module | args]) when name in ~w(python python3), do: read(module, args)
  defp read(name, args), do: powershell_or_package(name, args)

  defp powershell_or_package(name, args) do
    if String.downcase(name) in @powershell_http,
      do: powershell(name, args),
      else: package(name, args)
  end

  # -- http clients ------------------------------------------------------

  defp http(name, args) when name in ~w(curl curlie) do
    parsed = Options.parse(args, @curl)
    urls = Options.values(parsed, ["--url"]) ++ parsed.positional
    urls |> Enum.flat_map(&loose(&1, "http", "http", name)) |> or_dynamic(urls, "http", name)
  end

  defp http("wget", args) do
    parsed = Options.parse(args, @wget)

    parsed.positional
    |> Enum.flat_map(&loose(&1, "http", "http", "wget"))
    |> or_dynamic(parsed.positional, "http", "wget")
  end

  # HTTPie and xh: `[METHOD] URL [items…]`, where `:3000/x` is localhost.
  defp http(name, args) do
    scheme = if name in ~w(https xhs), do: "https", else: "http"

    case args |> Options.parse(@httpie) |> Map.fetch!(:positional) |> drop_method() do
      [":" <> rest | _items] -> loose("localhost:" <> rest, scheme, "http", name)
      [url | _items] -> url |> loose(scheme, "http", name) |> or_dynamic([url], "http", name)
      [] -> []
    end
  end

  defp drop_method([method | rest]) do
    if Regex.match?(~r/\A[A-Z]+\z/, method), do: rest, else: [method | rest]
  end

  defp drop_method([]), do: []

  # `Invoke-WebRequest -Uri https://…` or its first positional.
  defp powershell(name, args) do
    {uri, positional} = powershell_uri(args, nil, [])

    [uri | Enum.reverse(positional)]
    |> Enum.reject(&is_nil/1)
    |> Enum.take(1)
    |> Enum.flat_map(&loose(&1, "http", "http", name))
  end

  defp powershell_uri([option, value | rest], uri, acc) when is_binary(option) do
    cond do
      String.downcase(option) in ~w(-uri -url) -> powershell_uri(rest, value, acc)
      String.starts_with?(option, "-") -> powershell_uri(rest, uri, acc)
      true -> powershell_uri([value | rest], uri, [option | acc])
    end
  end

  defp powershell_uri([word], uri, acc),
    do: if(String.starts_with?(word, "-"), do: {uri, acc}, else: {uri, [word | acc]})

  defp powershell_uri([], uri, acc), do: {uri, acc}

  # -- remote shells and transfers -----------------------------------------

  defp remote_shell("mosh", args) do
    case Enum.reject(args, &String.starts_with?(&1, "-")) do
      [destination | _command] -> ssh_destination(destination, nil, "remote_shell", "mosh")
      [] -> []
    end
  end

  defp remote_shell(name, args) do
    parsed = Options.parse(args, @ssh)
    port = parsed |> Options.value(["-p"]) |> Address.port() || ssh_option_port(parsed)
    jumps = parsed |> Options.values(["-J"]) |> Enum.flat_map(&jump_hosts(&1, name))

    case parsed.positional do
      [destination | _remote_command] ->
        ssh_destination(destination, port, "remote_shell", name) ++ jumps

      [] ->
        jumps
    end
  end

  defp ssh_option_port(parsed) do
    parsed
    |> Options.values(["-o"])
    |> Enum.find_value(fn option ->
      case Regex.run(~r/\Aport[ =]+([0-9]+)\z/i, String.trim(option)) do
        [_, port] -> Address.port(port)
        nil -> nil
      end
    end)
  end

  defp jump_hosts(spec, name) do
    spec
    |> String.split(",", trim: true)
    |> Enum.flat_map(&ssh_destination(&1, nil, "remote_shell", name))
  end

  defp ssh_destination("ssh://" <> _ = url, _port, category, via),
    do: url |> Address.url() |> target(category, via, "parsed")

  defp ssh_destination(destination, port, category, via) do
    {spec, spec_port} = split_jump_port(destination)

    spec
    |> Address.user_host("ssh", spec_port || port)
    |> target(category, via, "parsed")
  end

  # `user@host:2222` in a `-J` list; an ssh destination has no port suffix
  # but splitting a bare `host` is harmless.
  defp split_jump_port(destination) do
    case Regex.run(~r/\A(.+):([0-9]+)\z/, destination) do
      [_, spec, port] -> {spec, Address.port(port)}
      nil -> {destination, nil}
    end
  end

  defp transfer("rsync", args) do
    parsed = Options.parse(args, @rsync)
    port = parsed |> Options.value(["--port"]) |> Address.port()
    Enum.flat_map(parsed.positional, &rsync_location(&1, port))
  end

  defp transfer(name, args) do
    parsed = Options.parse(args, if(name == "scp", do: @scp, else: @sftp))
    port = parsed |> Options.value(["-P"]) |> Address.port()
    Enum.flat_map(parsed.positional, &remote_location(&1, port, name))
  end

  defp rsync_location("rsync://" <> _ = url, _port),
    do: url |> Address.url() |> target("file_transfer", "rsync", "parsed")

  defp rsync_location(location, port) do
    case remote_spec(location) do
      {spec, "rsync"} ->
        spec |> Address.user_host("rsync", port) |> target("file_transfer", "rsync", "parsed")

      {spec, "ssh"} ->
        spec |> Address.user_host("ssh") |> target("file_transfer", "rsync", "parsed")

      nil ->
        []
    end
  end

  defp remote_location(location, port, name) do
    cond do
      String.contains?(location, "://") ->
        location |> Address.url() |> target("file_transfer", name, "parsed")

      spec = remote_spec(location) ->
        spec
        |> elem(0)
        |> Address.user_host("ssh", port)
        |> target("file_transfer", name, "parsed")

      name == "sftp" ->
        location |> Address.user_host("ssh", port) |> target("file_transfer", name, "parsed")

      true ->
        []
    end
  end

  # `[user@]host:path` (ssh) or `host::module` (rsync daemon): a colon
  # before any slash, and more than a drive letter before it.
  defp remote_spec(location) do
    case Regex.run(~r/\A([^\/:]{2,})(::?)/, location) do
      [_, spec, "::"] -> {spec, "rsync"}
      [_, spec, ":"] -> {spec, "ssh"}
      nil -> nil
    end
  end

  # -- version control -----------------------------------------------------

  defp git(args) do
    parsed = Options.parse(args, @git_global)

    case parsed.positional do
      [sub | rest] -> git(sub, args_after(args, sub) || rest)
      [] -> []
    end
  end

  # The arguments after the subcommand, options included.
  defp args_after(args, sub) do
    case Enum.split_while(args, &(&1 != sub)) do
      {_before, [^sub | rest]} -> rest
      _other -> nil
    end
  end

  defp git(sub, args) when sub in ~w(clone fetch pull push ls-remote) do
    case Options.parse(args, @git_sub).positional do
      [remote | _rest] -> git_remote(remote, sub)
      [] -> implied("vcs", nil, "git")
    end
  end

  defp git("submodule", ["add" | args]) do
    case Options.parse(args, @git_sub).positional do
      [url | _path] -> git_remote(url, "submodule")
      [] -> []
    end
  end

  defp git("submodule", ["update" | _args]), do: implied("vcs", nil, "git")
  defp git(_sub, _args), do: []

  defp git_remote(remote, sub) do
    cond do
      String.starts_with?(remote, "file://") ->
        []

      String.contains?(remote, "://") ->
        remote |> Address.url() |> target("vcs", "git", "parsed")

      spec = remote_spec(remote) ->
        spec |> elem(0) |> Address.user_host("ssh") |> target("vcs", "git", "parsed")

      Address.dynamic?(remote) ->
        dynamic("vcs", "git")

      # A configured remote's name (`origin`): it is on the network, where is
      # in `.git/config`. A local path is not a remote.
      sub == "clone" or String.contains?(remote, "/") ->
        []

      true ->
        implied("vcs", nil, "git")
    end
  end

  @forge_local ~w(help completion config alias version --version --help -h extension)

  defp forge(name, [sub | _rest] = args) when sub not in @forge_local do
    case Options.parse(args, %{long: ~w(--hostname --repo), short: "R"})
         |> Options.value(["--hostname"]) do
      nil -> implied("vcs", if(name == "gh", do: "api.github.com", else: "gitlab.com"), name)
      host -> host |> Address.host("https") |> target("vcs", name, "parsed")
    end
  end

  defp forge(_name, _args), do: []

  defp browser(name, args) do
    args
    |> Enum.filter(&String.match?(&1, ~r/\Ahttps?:\/\//i))
    |> Enum.flat_map(&(&1 |> Address.url() |> target("browser", name, "parsed")))
  end

  # -- package managers ----------------------------------------------------

  @registries %{
    "npm" =>
      {"registry.npmjs.org",
       ~w(install i in isntall add ci update up upgrade publish outdated audit view info show exec x dlx)},
    "pnpm" =>
      {"registry.npmjs.org", ~w(install i add update up upgrade outdated publish dlx fetch audit)},
    "yarn" => {"registry.npmjs.org", ~w(install add upgrade up dlx outdated npm)},
    "bun" => {"registry.npmjs.org", ~w(install i add update upgrade x outdated publish)},
    "pip" => {"pypi.org", ~w(install download wheel index)},
    "pip3" => {"pypi.org", ~w(install download wheel index)},
    "pipx" => {"pypi.org", ~w(install run upgrade upgrade-all inject)},
    "uv" => {"pypi.org", ~w(add sync lock pip tool)},
    "poetry" => {"pypi.org", ~w(add install update lock)},
    "conda" => {"conda.anaconda.org", ~w(install create update)},
    "mamba" => {"conda.anaconda.org", ~w(install create update)},
    "cargo" => {"crates.io", ~w(install add fetch update search publish)},
    "go" => {"proxy.golang.org", ~w(get install mod)},
    "gem" => {"rubygems.org", ~w(install update fetch)},
    "bundle" => {"rubygems.org", ~w(install update add)},
    "composer" => {"packagist.org", ~w(install require update)},
    "brew" => {"formulae.brew.sh", ~w(install upgrade update tap reinstall fetch)},
    "apt" => {nil, ~w(install update upgrade full-upgrade)},
    "apt-get" => {nil, ~w(install update upgrade dist-upgrade)},
    "dnf" => {nil, ~w(install update upgrade)},
    "yum" => {nil, ~w(install update upgrade)},
    "apk" => {nil, ~w(add update upgrade)}
  }

  @runners %{
    "npx" => "registry.npmjs.org",
    "bunx" => "registry.npmjs.org",
    "pnpx" => "registry.npmjs.org",
    "uvx" => "pypi.org"
  }

  defp package(name, _args) when is_map_key(@runners, name),
    do: implied("package_registry", @runners[name], name)

  defp package("mix", [task | _rest]) do
    if task in ~w(deps.get deps.update hex.info hex.outdated hex.publish hex.search local.hex local.rebar archive.install),
      do: implied("package_registry", "hex.pm", "mix"),
      else: []
  end

  defp package("yarn", []), do: implied("package_registry", "registry.npmjs.org", "yarn")
  defp package(name, args) when is_map_key(@registries, name), do: registry(name, args)
  defp package(_name, _args), do: []

  defp registry(name, args) do
    {host, subcommands} = @registries[name]
    parsed = Options.parse(args, @registry)

    with [sub | _rest] <- parsed.positional,
         true <- sub in subcommands,
         false <- go_mod_local?(name, parsed.positional) do
      registry_targets(parsed, host, name)
    else
      _local -> []
    end
  end

  # `go mod tidy|download` fetch modules; `go mod init|edit|graph` do not.
  defp go_mod_local?("go", ["mod", sub | _rest]), do: sub not in ~w(download tidy vendor)
  defp go_mod_local?(_name, _positional), do: false

  defp registry_targets(parsed, host, name) do
    case Options.values(
           parsed,
           ~w(--registry --index-url --extra-index-url --index --default-index -i)
         ) do
      [] ->
        implied("package_registry", host, name)

      urls ->
        Enum.flat_map(
          urls,
          &(&1 |> Address.loose("https") |> target("package_registry", name, "parsed"))
        )
    end
  end

  # -- containers, clouds, databases, probes -------------------------------

  defp container(name, args) do
    parsed = Options.parse(args, @docker)

    case parsed.positional do
      [sub, image | _rest] when sub in ~w(pull push) ->
        image_registry(image, name)

      ["image", sub, image | _rest] when sub in ~w(pull push) ->
        image_registry(image, name)

      ["login", server | _rest] ->
        server |> Address.loose("https") |> target("container_registry", name, "parsed")

      ["login"] ->
        implied("container_registry", "docker.io", name)

      _other ->
        []
    end
  end

  # `ghcr.io/org/app:1`, `localhost:5000/app`, `nginx` (Docker Hub).
  defp image_registry(image, via) do
    case String.split(image, "/", parts: 2) do
      [first, _path] ->
        if String.contains?(first, [".", ":"]) or first == "localhost",
          do: first |> Address.loose("https") |> target("container_registry", via, "parsed"),
          else: implied("container_registry", "docker.io", via)

      [_name] ->
        if Address.dynamic?(image),
          do: dynamic("container_registry", via),
          else: implied("container_registry", "docker.io", via)
    end
  end

  @cloud_local ~w(help completion version config configure kustomize plugin fmt validate
                  template lint create package init-config --help -h --version)

  defp cloud(name, [sub | _rest] = args) when sub not in @cloud_local do
    parsed =
      Options.parse(args, %{long: ~w(--endpoint-url --server --kubeconfig --context), short: "s"})

    cond do
      name in ~w(terraform tofu) and sub == "init" ->
        implied("package_registry", "registry.terraform.io", name)

      name == "helm" and sub == "repo" ->
        helm_repo(args)

      url = Options.value(parsed, ["--endpoint-url", "--server", "-s"]) ->
        url |> Address.loose("https") |> target("cloud_cli", name, "parsed")

      true ->
        implied("cloud_cli", nil, name)
    end
  end

  defp cloud(_name, _args), do: []

  defp helm_repo(["repo", "add", _name, url | _rest]),
    do: url |> Address.loose("https") |> target("package_registry", "helm", "parsed")

  defp helm_repo(["repo", "update" | _rest]), do: implied("package_registry", nil, "helm")
  defp helm_repo(_args), do: []

  defp database(name, args) do
    parsed = Options.parse(args, db_spec(name))
    scheme = db_scheme(name)
    port = parsed |> Options.value(["--port", "-p", "-P"]) |> Address.port()
    uris = parsed.positional ++ Options.values(parsed, ["--uri", "-u"])
    uri_targets = Enum.flat_map(uris, &db_uri(&1, name))

    case Options.value(parsed, ["--host", "-h"]) do
      nil -> uri_targets
      "/" <> _socket -> uri_targets
      host -> db_host(host, scheme, port, name) ++ uri_targets
    end
  end

  # `mysql -p` prompts for a password and takes no separate value; every
  # other client's `-p` is the port.
  defp db_spec(name) when name in ~w(mysql mysqldump mysqladmin mariadb),
    do: %{@db | short: String.replace(@db.short, "p", "")}

  defp db_spec(_name), do: @db

  defp db_host(host, scheme, port, name) do
    host
    |> String.split(",")
    |> hd()
    |> Address.host(scheme, port)
    |> target("database", name, "parsed")
  end

  defp db_scheme(name) do
    cond do
      String.starts_with?(name, "pg") or name in ~w(psql createdb dropdb) -> "postgres"
      name in ~w(mysql mysqldump mysqladmin mariadb) -> "mysql"
      name in ~w(redis-cli valkey-cli) -> "redis"
      String.starts_with?(name, "mongo") -> "mongodb"
      true -> "clickhouse"
    end
  end

  # `postgres://u:p@db:5432/app`, `mongodb+srv://cluster.example.net`, or a
  # libpq conninfo string `host=db port=5433 dbname=app`.
  defp db_uri(word, name) do
    cond do
      String.match?(word, ~r/\A(postgres(ql)?|mysql|rediss?|mongodb(\+srv)?):\/\//i) ->
        word |> first_host() |> Address.url() |> target("database", name, "parsed")

      String.match?(word, ~r/(\A|\s)host=/) ->
        conninfo(word, name)

      true ->
        []
    end
  end

  # A multi-host URI (`mongodb://a:1,b:2/db`) reads as its first host.
  defp first_host(url) do
    case String.split(url, "://", parts: 2) do
      [scheme, rest] -> scheme <> "://" <> (rest |> String.split(",") |> hd())
      [_url] -> url
    end
  end

  defp conninfo(word, name) do
    pairs = for [_, k, v] <- Regex.scan(~r/(\w+)=(\S+)/, word), into: %{}, do: {k, v}

    case pairs["host"] do
      nil ->
        []

      "/" <> _socket ->
        []

      host ->
        host
        |> Address.host("postgres", Address.port(pairs["port"]))
        |> target("database", name, "parsed")
    end
  end

  defp probe(name, args) when name in ~w(nc ncat netcat) do
    if Options.flag?(args, ~w(--listen), "l"),
      do: [],
      else: args |> Options.parse(@nc) |> Map.fetch!(:positional) |> host_and_port(name)
  end

  defp probe("telnet", args),
    do: args |> Enum.reject(&String.starts_with?(&1, "-")) |> host_and_port("telnet")

  defp probe("dig", args) do
    positional = Options.parse(args, @dig).positional
    {servers, names} = Enum.split_with(positional, &String.starts_with?(&1, "@"))
    name = Enum.find(names, &String.contains?(&1, "."))

    Enum.flat_map(servers, &probe_host(String.trim_leading(&1, "@"), "dig")) ++
      if(name, do: probe_host(name, "dig"), else: [])
  end

  defp probe(name, args) when name in ~w(ping ping6) do
    case args |> Options.parse(@ping) |> Map.fetch!(:positional) |> List.last() do
      nil -> []
      host -> probe_host(host, name)
    end
  end

  defp probe(name, args) do
    case args |> Options.parse(@probe) |> Map.fetch!(:positional) do
      [host | _rest] -> probe_host(host, name)
      [] -> []
    end
  end

  defp host_and_port([host, port | _rest], via) do
    host |> Address.host(nil, Address.port(port)) |> target("network_probe", via, "parsed")
  end

  defp host_and_port([host], via), do: probe_host(host, via)
  defp host_and_port([], _via), do: []

  defp probe_host(host, via),
    do: host |> Address.host(nil) |> target("network_probe", via, "parsed")

  # -- constructors ----------------------------------------------------

  defp loose(word, scheme, category, via),
    do: word |> Address.loose(scheme) |> target(category, via, "parsed")

  # A program that always reaches the network, given only words built at
  # run time (`curl "$URL"`, `xargs curl {}`), reached somewhere unnamed.
  defp or_dynamic([], words, category, via) do
    if Enum.any?(words, &Address.dynamic?/1), do: dynamic(category, via), else: []
  end

  defp or_dynamic(targets, _words, _category, _via), do: targets

  defp target({:ok, address}, category, via, confidence),
    do: [Map.merge(address, %{category: category, via: via, confidence: confidence})]

  defp target(:dynamic, category, via, _confidence), do: dynamic(category, via)
  defp target(:error, _category, _via, _confidence), do: []

  defp implied(category, host, via),
    do: [
      %{category: category, host: host, port: nil, scheme: nil, via: via, confidence: "implied"}
    ]

  defp dynamic(category, via),
    do: [
      %{category: category, host: nil, port: nil, scheme: nil, via: via, confidence: "dynamic"}
    ]
end
