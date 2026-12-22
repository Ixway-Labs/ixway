defmodule Ixway.Operator.ColdFallbackConfigTest do
  use ExUnit.Case, async: true

  test "a fresh VM can decode fallback triggers before any routing or test module warms their atoms" do
    # Keep trigger names as strings in this script: an atom in its source
    # would recreate the warmed-test blind spot that hid the cold-start bug.
    script = """
    primary = %{"backend" => "p", "model" => "p"}
    reserve = %{"backend" => "r", "model" => "r"}
    config = %{"name" => "ixway/cold", "capability" => "standard",
      "targets" => [primary, reserve], "fallbacks" => %{"safety" => reserve, "capacity" => reserve}}
    decoded = Ixway.Operator.GatewayConfig.runtime_intent!(config)
    IO.puts(decoded.fallbacks |> Map.keys() |> Enum.map(&Atom.to_string/1) |> Enum.sort() |> Enum.join(","))
    """

    paths = Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin"))
    # CI may inherit a latin1 locale; keep the child VM's encoding deterministic.
    args = ["--erl", "+S 2:2 +fnu"] ++ Enum.flat_map(paths, &["-pa", &1]) ++ ["-e", script]

    assert {"capacity,safety\n", 0} =
             System.cmd(System.find_executable("elixir"), args, stderr_to_stdout: true)
  end
end
