defmodule Ixway.Demo.Observed.Command do
  @moduledoc "Named, foreground-only commands; actual output and exit status remain in the transcript."
  @behaviour Lemieux.Tool
  alias Ixway.Demo.Observed.Environment
  @impl true
  def name, do: "harbor_command"
  @impl true
  def description,
    do:
      "Run an approved Harbor command. Supply its catalog name and optional argv strings. Output includes the actual exit status; a failure is evidence."

  @impl true
  def schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "name" => %{"type" => "string"},
        "args" => %{"type" => "array", "items" => %{"type" => "string"}}
      },
      "required" => ["name"],
      "additionalProperties" => false
    }

  @impl true
  def run(%{"name" => name} = args, %{environment: {Environment, state}}) do
    with {:ok, events} <- Environment.command(state, name, Map.get(args, "args", [])) do
      events = Enum.to_list(events)

      output =
        Enum.map_join(events, "", fn
          {:data, bytes} -> bytes
          {:exit_status, status} -> "\n[exit status #{status}]"
          other -> "\n[command #{inspect(other)}]"
        end)

      if List.last(events) == {:exit_status, 0},
        do: {:ok, output},
        else: {:error, output}
    end
  end

  def run(_, _), do: {:error, "Unapproved command environment"}
end
