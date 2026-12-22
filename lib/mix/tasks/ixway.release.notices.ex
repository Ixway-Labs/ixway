defmodule Mix.Tasks.Ixway.Release.Notices do
  @moduledoc """
  Collects the license and notice files for everything an assembled release ships.

      MIX_ENV=prod mix ixway.release.notices _build/prod/rel/ixway /app/third-party

  The runtime system and every application directory under the release's
  `lib/` get one row in `INDEX`, keyed by that directory's name:

    * A dependency's `LICENSE*`, `LICENCE*`, `NOTICE*` and `COPYING*` files (and
      `LICENSES/` directories) are copied into a directory named after it. A
      sparse Git checkout reads them from the checked-out revision instead.
    * Elixir's applications share Elixir's own license and notice files.
    * The runtime system (`erts-*`), Erlang/OTP applications and Hex packages
      that declare Apache-2.0 without carrying its text refer to the single
      `Apache-2.0.txt`. The code ERTS vendors has its notices in
      `rel/notices/erts/`.
    * `ixway` itself refers to the gateway's `LICENSE` and `NOTICE`, which the
      image installs beside this directory.

  Heroicons and daisyUI are compiled into the static assets and have no
  release application, so they are listed by name. The other third-party
  material in the static assets, the vendored Topbar and Tailwind CSS's
  generated styles, carries its notice in the gateway's `NOTICE`.

  `rel/notices/APP/` holds maintained texts for material a dependency bundles
  without carrying its notice, such as the Mozilla CA bundle inside castore.
  They are copied beside that dependency's own files. A supplement for a
  dependency that no longer ships fails the task. `rel/notices/SHA256SUMS`
  pins each supplement; the image build and `qualify-container.sh` check that
  each pinned supplement is in the image unchanged and named in `INDEX`, so
  regenerating a supplement updates its pin too.

  The task fails when a shipped dependency carries no license file and does
  not declare Apache-2.0. A new dependency therefore cannot reach the image
  without its notice. The container image copies the output to
  `/usr/share/doc/ixway/third-party`.

  This task does not collect the notices of components statically linked into
  prebuilt native libraries, or of the base image's operating system packages.
  """

  use Mix.Task

  alias Mix.Dep.Lock

  @shortdoc "Collects third-party license and notice files for a release"

  # Dependencies compiled into priv/static by Tailwind rather than shipped as
  # OTP applications. Mix.Tasks.Ixway.Release.NoticesTest keeps this list in
  # step with the project's `compile: false` dependencies.
  @asset_deps [:heroicons, :daisyui]
  @elixir_apps ~w(eex elixir ex_unit iex logger mix)
  @license_file ~r/\A(LICEN[CS]E|NOTICE|COPYING)/i

  @doc "The dependencies that ship only inside the compiled static assets."
  @spec asset_deps() :: [atom()]
  def asset_deps, do: @asset_deps

  @impl Mix.Task
  def run(args) do
    case OptionParser.parse(args, strict: []) do
      {[], [release, output], []} ->
        result =
          collect(release, output,
            deps_path: Mix.Project.deps_path(),
            lock: Lock.read(),
            apache_license: Path.expand("sdk/LICENSE"),
            elixir_root: Path.expand("../..", :code.lib_dir(:elixir)),
            otp_lib_dir: to_string(:code.lib_dir()),
            supplements: Path.expand("rel/notices")
          )

        case result do
          {:ok, rows} ->
            Mix.shell().info("Wrote notices for #{length(rows)} components to #{output}")

          {:error, problems} ->
            Mix.raise("cannot collect release notices:\n  " <> Enum.join(problems, "\n  "))
        end

      _otherwise ->
        Mix.raise("usage: mix ixway.release.notices RELEASE_DIR OUTPUT_DIR")
    end
  end

  @typedoc "Paths and lock entries the collection reads, injected for tests."
  @type options :: [
          deps_path: Path.t(),
          lock: map(),
          apache_license: Path.t(),
          elixir_root: Path.t(),
          otp_lib_dir: Path.t(),
          supplements: Path.t()
        ]

  @doc """
  Writes the notices for `release` into `output` and returns the `INDEX` rows,
  or a description of each component whose license could not be established
  and each supplement that no shipped dependency uses.
  """
  @spec collect(release :: Path.t(), output :: Path.t(), options :: options()) ::
          {:ok, [[String.t()]]} | {:error, [String.t()]}
  def collect(release, output, options) do
    File.rm_rf!(output)
    File.mkdir_p!(output)
    File.cp!(Keyword.fetch!(options, :apache_license), Path.join(output, "Apache-2.0.txt"))

    shipped =
      release
      |> Path.join("lib")
      |> File.ls!()
      |> Enum.sort()
      |> Enum.map(&{&1, application(&1)})

    # An assembled release carries the runtime system beside lib/.
    runtime =
      for erts <- release |> Path.join("erts-*") |> Path.wildcard() |> Enum.sort(),
          do: {Path.basename(erts), runtime_system(output, options)}

    assets =
      for app <- @asset_deps do
        name = Atom.to_string(app)
        {name <> " (static assets)", dependency(name, output, options)}
      end

    entries =
      runtime ++
        Enum.map(shipped, fn {dir, app} -> {dir, component(app, dir, output, options)} end) ++
        assets

    unlicensed =
      for {dir, :error} <- entries,
          do: "#{dir}: no license file, and the package does not declare Apache-2.0"

    case unlicensed ++ unused_supplements(entries, options) do
      [] ->
        rows = for {dir, {:ok, row}} <- entries, do: [dir | row]
        write_index(output, rows)
        {:ok, rows}

      problems ->
        {:error, problems}
    end
  end

  # A supplement for a dependency that no longer ships is stale: removing the
  # dependency must remove its supplement too.
  defp unused_supplements(entries, options) do
    supplements = Keyword.fetch!(options, :supplements)
    shipped = for {dir, {:ok, _row}} <- entries, do: application_name(dir)

    for app <- supplement_apps(supplements), app not in shipped do
      "#{Path.join(supplements, app)}: no shipped dependency named #{app}"
    end
  end

  defp supplement_apps(supplements) do
    case File.ls(supplements) do
      {:ok, names} -> names |> Enum.filter(&File.dir?(Path.join(supplements, &1))) |> Enum.sort()
      {:error, :enoent} -> []
    end
  end

  defp application_name(dir) do
    case String.split(dir, " ", parts: 2) do
      [name, "(static assets)"] -> name
      [release_dir] -> application(release_dir)
    end
  end

  # ERTS vendors PCRE2, AsmJit, Ryu and Zstandard; their notices are kept in
  # rel/notices/erts.
  defp runtime_system(output, options) do
    supplied =
      copy_supplements(
        Path.join(Keyword.fetch!(options, :supplements), "erts"),
        Path.join(output, "erts")
      )

    files = Enum.map_join(Enum.sort(supplied), "", &" erts/#{&1}")
    {:ok, ["Erlang/OTP", "Apache-2.0", "Apache-2.0.txt" <> files]}
  end

  defp application(dir) do
    case Regex.run(~r/\A(.+?)-\d[\w.+-]*\z/, dir) do
      [_, app] -> app
      nil -> Mix.raise("not a release application directory: #{dir}")
    end
  end

  defp component("ixway", _dir, _output, _options),
    do: {:ok, ["first-party", "AGPL-3.0-only", "../LICENSE ../NOTICE"]}

  defp component(app, _dir, output, options) when app in @elixir_apps do
    root = Keyword.fetch!(options, :elixir_root)
    target = Path.join(output, "elixir")

    unless File.dir?(target) do
      copied = copy_license_files(root, target)
      if copied == [], do: Mix.raise("Elixir at #{root} carries no license file")
    end

    files = target |> File.ls!() |> Enum.sort() |> Enum.map_join(" ", &"elixir/#{&1}")
    {:ok, ["Elixir", "Apache-2.0", files]}
  end

  defp component(app, dir, output, options) do
    otp_lib_dir = Keyword.fetch!(options, :otp_lib_dir)

    if File.dir?(Path.join(otp_lib_dir, dir)) do
      {:ok, ["Erlang/OTP", "Apache-2.0", "Apache-2.0.txt"]}
    else
      dependency(app, output, options)
    end
  end

  defp dependency(app, output, options) do
    source = Path.join(Keyword.fetch!(options, :deps_path), app)
    target = Path.join(output, app)
    declared = declared_licenses(source)
    origin = origin(Keyword.fetch!(options, :lock), app)

    packaged = copy_license_files(source, target) ++ copy_git_license_files(source, target)
    supplemented = copy_supplements(Path.join(Keyword.fetch!(options, :supplements), app), target)
    listed = (packaged ++ supplemented) |> Enum.uniq() |> Enum.sort() |> Enum.map(&"#{app}/#{&1}")

    case packaged do
      [] when declared == ["Apache-2.0"] ->
        files = ["Apache-2.0.txt (the package carries no license file)" | listed]
        {:ok, [origin, "Apache-2.0", Enum.join(files, " ")]}

      [] ->
        :error

      _copied ->
        {:ok, [origin, Enum.join(declared, ", "), Enum.join(listed, " ")]}
    end
  end

  # Maintained texts for material a package bundles without carrying its
  # notice, such as the Mozilla CA bundle inside castore.
  defp copy_supplements(source, target) do
    case File.ls(source) do
      {:ok, names} ->
        File.mkdir_p!(target)
        for name <- names, do: File.cp_r!(Path.join(source, name), Path.join(target, name))
        names

      {:error, :enoent} ->
        []
    end
  end

  defp copy_license_files(source, target) do
    for name <- File.ls!(source), name =~ @license_file do
      File.mkdir_p!(target)
      File.cp_r!(Path.join(source, name), Path.join(target, name))
      name
    end
  end

  # Sparse Git dependencies (Heroicons, daisyUI) check out only their asset
  # directory; the repository's own license stays in the revision's tree.
  defp copy_git_license_files(source, target) do
    with true <- File.dir?(Path.join(source, ".git")),
         {names, 0} <- System.cmd("git", ["-C", source, "ls-tree", "--name-only", "HEAD"]) do
      for name <- String.split(names, "\n", trim: true),
          name =~ @license_file,
          not File.exists?(Path.join(source, name)) do
        {contents, 0} = System.cmd("git", ["-C", source, "show", "HEAD:" <> name])
        File.mkdir_p!(target)
        File.write!(Path.join(target, name), contents)
        name
      end
    else
      _not_git -> []
    end
  end

  defp declared_licenses(source) do
    with {:ok, terms} <- :file.consult(Path.join(source, "hex_metadata.config")),
         {"licenses", licenses} <- List.keyfind(terms, "licenses", 0) do
      licenses
    else
      _missing -> ["see files"]
    end
  end

  defp origin(lock, app) do
    case Enum.find_value(lock, fn {name, entry} -> Atom.to_string(name) == app && entry end) do
      {:hex, package, version, _, _, _, _, _} -> "hex:#{package}@#{version}"
      {:git, url, revision, _} -> "git:#{url}@#{revision}"
      _unlocked -> "unlocked"
    end
  end

  defp write_index(output, rows) do
    header = """
    # Third-party components in this ixway release, one per line:
    # release directory, source, declared licenses, files in this directory.
    # The gateway's own LICENSE and NOTICE are in the parent directory.
    """

    lines = Enum.map(rows, &(Enum.join(&1, "\t") <> "\n"))
    File.write!(Path.join(output, "INDEX"), [header | lines])
  end
end
