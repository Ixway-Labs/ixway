defmodule Ixway.DocsEmbeddingTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @repo Path.expand("../..", __DIR__)

  setup %{tmp_dir: root} do
    File.mkdir_p!(Path.join(root, "lib/ixway/docs"))

    for path <- ~w(lib/ixway/docs.ex lib/ixway/docs/parser.ex lib/ixway/docs/diagram.ex) do
      File.cp!(Path.join(@repo, path), Path.join(root, path))
    end

    File.mkdir_p!(Path.join(root, "docs"))
    File.cp_r!(Path.join(@repo, "docs/configure"), Path.join(root, "docs/configure"))
    :ok
  end

  test "compiled guide and glossary survive removal of source documents", %{tmp_dir: root} do
    {output, status} =
      compile(root, """
      File.rm_rf!(Path.join(root, "docs"))
      %{id: "judges-and-experiments#judges"} =
        Ixway.Docs.section("judges-and-experiments#judges")
      true = Enum.any?(Ixway.Docs.glossary(), fn entry ->
        entry.term == "System One" and is_binary(entry.definition) and entry.definition != ""
      end)
      """)

    assert status == 0, output
  end

  test "a build without the configuration guide fails instead of embedding an empty catalog", %{
    tmp_dir: root
  } do
    File.rm_rf!(Path.join(root, "docs"))
    {output, status} = compile(root)

    assert status != 0
    assert output =~ "configuration guide is missing required pages:"
    assert output =~ "glossary"
  end

  test "a build missing one required page fails with its name", %{tmp_dir: root} do
    File.rm!(Path.join(root, "docs/configure/glossary.md"))
    {output, status} = compile(root)

    assert status != 0
    assert output =~ "configuration guide is missing required pages: glossary."
  end

  defp compile(root, after_compile \\ "") do
    script = """
    [root] = System.argv()
    Code.require_file(Path.join(root, "lib/ixway/docs/parser.ex"))
    Code.require_file(Path.join(root, "lib/ixway/docs/diagram.ex"))
    Code.require_file(Path.join(root, "lib/ixway/docs.ex"))
    #{after_compile}
    """

    System.cmd("elixir", ["--erl", "+S 2:2", "-e", script, root], stderr_to_stdout: true)
  end
end
