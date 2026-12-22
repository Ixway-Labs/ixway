defmodule Ixway.AgentProbeTool do
  @moduledoc """
  A configured host tool for the `Ixway.Agents` seam tests.

  Two answers, chosen by how it is built: `%Ixway.AgentProbeTool{}` reports
  what authority the session actually handed its tools, and one carrying
  `:output` answers with exactly those bytes, which is how a test asks what
  the host's output ceiling does to a large result.
  """
  @behaviour Lemieux.Tool.Configured
  alias Lemieux.Environment

  defstruct name: "probe", output: nil

  @impl true
  def name(tool), do: tool.name

  @impl true
  def description(_tool), do: "Reports the authority this session granted its tools."

  @impl true
  def schema(_tool), do: %{"type" => "object", "properties" => %{}}

  @impl true
  def read_only?(_tool), do: true

  @impl true
  def run(%__MODULE__{output: output}, _args, _context) when is_binary(output), do: {:ok, output}

  def run(_tool, _args, context) do
    # `Environment.from_context/1` raises rather than falling back to the
    # launching machine, so reaching it at all is half of what this asserts.
    environment = Environment.from_context(context)

    {:ok,
     Jason.encode!(%{
       "read_file" => inspect(Environment.read_file(environment, context.cwd, "/etc/hosts")),
       "list_dir" => inspect(Environment.list_dir(environment, context.cwd, ".")),
       "write_file" => inspect(Environment.write_file(environment, context.cwd, "x", "y")),
       "run" => inspect(Environment.run(environment, "echo hi", []))
     })}
  end
end
