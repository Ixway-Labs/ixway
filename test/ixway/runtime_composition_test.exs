defmodule Ixway.RuntimeCompositionTest do
  use ExUnit.Case, async: true

  test "a relocated release runtime config reads policy from the packaged application" do
    directory =
      Path.join(System.tmp_dir!(), "ixway-runtime-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    runtime = Path.join(directory, "runtime.exs")
    File.cp!("config/runtime.exs", runtime)

    # Mix releases move this file away from the source config directory. Read it
    # from that unrelated location in another VM so runtime env scrubbing cannot
    # affect this suite. Its code path supplies the application's real priv.
    script = """
    config = Config.Reader.read!(hd(System.argv()), env: :test, target: :host)
    :standalone = config[:ixway][Ixway.Installation][:mode]
    IO.puts("packaged runtime policy loaded")
    """

    paths = Path.expand("#{Mix.Project.build_path()}/lib/*/ebin")

    {output, status} =
      System.cmd("elixir", ["--erl", "+S 2:2", "-pa", paths, "-e", script, runtime],
        cd: directory,
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "packaged runtime policy loaded"
  end
end
