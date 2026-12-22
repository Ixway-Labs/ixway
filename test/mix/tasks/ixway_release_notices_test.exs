defmodule Mix.Tasks.Ixway.Release.NoticesTest do
  use ExUnit.Case, async: true

  alias Mix.Dep.Lock
  alias Mix.Tasks.Ixway.Release.Notices

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    paths = %{
      release: Path.join(tmp_dir, "rel"),
      deps: Path.join(tmp_dir, "deps"),
      otp: Path.join(tmp_dir, "otp/lib"),
      elixir: Path.join(tmp_dir, "elixir"),
      supplements: Path.join(tmp_dir, "notices"),
      output: Path.join(tmp_dir, "third-party")
    }

    write(Path.join(tmp_dir, "Apache-2.0"), "Apache License\nVersion 2.0\n")
    write(Path.join(paths.elixir, "LICENSE"), "Elixir license\n")
    File.mkdir_p!(Path.join(paths.release, "erts-17.1.2"))
    File.mkdir_p!(Path.join(paths.otp, "kernel-11.0.4"))

    for dir <- ~w(ixway-2026.1.0 kernel-11.0.4 elixir-1.20.5) do
      File.mkdir_p!(Path.join([paths.release, "lib", dir]))
    end

    for app <- Notices.asset_deps() do
      write(Path.join([paths.deps, to_string(app), "LICENSE"]), "MIT License (#{app})\n")
    end

    options = [
      deps_path: paths.deps,
      lock: %{
        mit_dep: {:hex, :mit_dep, "1.2.0", "", [:mix], [], "hexpm", ""},
        bare_apache: {:hex, :bare_apache, "0.3.0", "", [:mix], [], "hexpm", ""}
      },
      apache_license: Path.join(tmp_dir, "Apache-2.0"),
      elixir_root: paths.elixir,
      otp_lib_dir: paths.otp,
      supplements: paths.supplements
    ]

    %{paths: paths, options: options}
  end

  test "each shipped component gets a row and its own license and notice files",
       %{paths: paths, options: options} do
    ship(paths, "mit_dep-1.2.0")
    package(paths, "mit_dep", ["MIT"], %{"LICENSE.md" => "MIT (c) Someone\n", "NOTICE" => "n\n"})
    ship(paths, "bare_apache-0.3.0")
    package(paths, "bare_apache", ["Apache-2.0"], %{})

    assert {:ok, rows} = Notices.collect(paths.release, paths.output, options)

    assert Enum.map(rows, &hd/1) == [
             "erts-17.1.2",
             "bare_apache-0.3.0",
             "elixir-1.20.5",
             "ixway-2026.1.0",
             "kernel-11.0.4",
             "mit_dep-1.2.0",
             "heroicons (static assets)",
             "daisyui (static assets)"
           ]

    index = File.read!(Path.join(paths.output, "INDEX"))

    assert index =~
             "mit_dep-1.2.0\thex:mit_dep@1.2.0\tMIT\tmit_dep/LICENSE.md mit_dep/NOTICE\n"

    assert index =~ "bare_apache-0.3.0\thex:bare_apache@0.3.0\tApache-2.0\tApache-2.0.txt"
    assert index =~ "kernel-11.0.4\tErlang/OTP\tApache-2.0\tApache-2.0.txt\n"
    assert index =~ "elixir-1.20.5\tElixir\tApache-2.0\telixir/LICENSE\n"
    assert index =~ "ixway-2026.1.0\tfirst-party\tAGPL-3.0-only\t../LICENSE ../NOTICE\n"

    assert File.read!(Path.join(paths.output, "mit_dep/LICENSE.md")) == "MIT (c) Someone\n"
    assert File.read!(Path.join(paths.output, "mit_dep/NOTICE")) == "n\n"
    assert File.read!(Path.join(paths.output, "elixir/LICENSE")) == "Elixir license\n"
    assert File.read!(Path.join(paths.output, "Apache-2.0.txt")) =~ "Apache License"
    assert File.read!(Path.join(paths.output, "heroicons/LICENSE")) =~ "heroicons"
    refute File.exists?(Path.join(paths.output, "bare_apache"))
  end

  test "a shipped dependency without a license file or declared Apache-2.0 fails",
       %{paths: paths, options: options} do
    ship(paths, "bare_mit-1.0.0")
    package(paths, "bare_mit", ["MIT"], %{"README.md" => "MIT, somewhere\n"})

    assert Notices.collect(paths.release, paths.output, options) ==
             {:error,
              ["bare_mit-1.0.0: no license file, and the package does not declare Apache-2.0"]}

    refute File.exists?(Path.join(paths.output, "INDEX"))
  end

  test "a maintained supplement is copied beside the package's own files",
       %{paths: paths, options: options} do
    ship(paths, "bare_apache-0.3.0")
    package(paths, "bare_apache", ["Apache-2.0"], %{})
    write(Path.join([paths.supplements, "bare_apache", "MPL-2.0.txt"]), "bundled data terms\n")
    write(Path.join([paths.supplements, "erts", "VENDORED.txt"]), "pcre2\n")

    assert {:ok, _rows} = Notices.collect(paths.release, paths.output, options)

    assert File.read!(Path.join(paths.output, "INDEX")) =~
             "bare_apache-0.3.0\thex:bare_apache@0.3.0\tApache-2.0\t" <>
               "Apache-2.0.txt (the package carries no license file) bare_apache/MPL-2.0.txt\n"

    assert File.read!(Path.join(paths.output, "bare_apache/MPL-2.0.txt")) ==
             "bundled data terms\n"

    assert File.read!(Path.join(paths.output, "INDEX")) =~
             "erts-17.1.2\tErlang/OTP\tApache-2.0\tApache-2.0.txt erts/VENDORED.txt\n"

    assert File.read!(Path.join(paths.output, "erts/VENDORED.txt")) == "pcre2\n"
  end

  test "a supplement for a dependency that no longer ships fails",
       %{paths: paths, options: options} do
    write(Path.join([paths.supplements, "removed_dep", "NOTICE"]), "stale\n")

    assert {:error, [problem]} = Notices.collect(paths.release, paths.output, options)
    assert problem =~ "removed_dep: no shipped dependency named removed_dep"
  end

  test "a sparse Git checkout's license is read from its revision",
       %{paths: paths, options: options} do
    checkout = Path.join(paths.deps, "daisyui")
    File.rm!(Path.join(checkout, "LICENSE"))
    write(Path.join(checkout, "LICENSE"), "MIT License\n\nCopyright (c) 2020 Pouya Saadeghi\n")
    git(checkout, ~w(init --quiet))
    git(checkout, ~w(add LICENSE))
    git(checkout, ~w(-c user.name=t -c user.email=t@example.com commit --quiet -m license))
    File.rm!(Path.join(checkout, "LICENSE"))

    assert {:ok, _rows} = Notices.collect(paths.release, paths.output, options)
    assert File.read!(Path.join(paths.output, "daisyui/LICENSE")) =~ "Pouya Saadeghi"
  end

  test "the asset-only list matches the project's uncompiled production dependencies" do
    uncompiled =
      for {app, opts} <- deps_with_options(Mix.Project.config()[:deps]),
          opts[:compile] == false,
          :prod in List.wrap(Keyword.get(opts, :only, :prod)),
          do: app

    assert Enum.sort(uncompiled) == Enum.sort(Notices.asset_deps())
  end

  test "every maintained supplement names a locked dependency or the runtime system" do
    locked = ["erts" | Lock.read() |> Map.keys() |> Enum.map(&Atom.to_string/1)]

    # The pin manifest beside them (SHA256SUMS) is a file, not a supplement.
    for app <- File.ls!("rel/notices"), File.dir?(Path.join("rel/notices", app)) do
      assert app in locked, "rel/notices/#{app} names no locked dependency"
      assert File.ls!(Path.join("rel/notices", app)) != []
    end
  end

  defp deps_with_options(deps) do
    for dep <- deps do
      case dep do
        {app, opts} when is_list(opts) -> {app, opts}
        {app, _requirement, opts} -> {app, opts}
        {app, _requirement} -> {app, []}
      end
    end
  end

  defp ship(paths, dir), do: File.mkdir_p!(Path.join([paths.release, "lib", dir]))

  defp package(paths, app, licenses, files) do
    dir = Path.join(paths.deps, app)

    write(
      Path.join(dir, "hex_metadata.config"),
      ~s({<<"licenses">>,[#{Enum.map_join(licenses, ",", &"<<\"#{&1}\">>")}]}.\n)
    )

    for {name, contents} <- files, do: write(Path.join(dir, name), contents)
  end

  defp write(path, contents) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
  end

  defp git(dir, args), do: {_, 0} = System.cmd("git", ["-C", dir | args])
end
