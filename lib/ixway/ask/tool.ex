defmodule Ixway.Ask.Tool do
  @moduledoc """
  The existing scoped query operations as native Lemieux host tools.

  A struct rather than a module because each one is bound to a question's
  host process. `Lemieux.Tool.Configured` is the contract for that shape;
  declaring it is what makes a renamed or re-arited callback a compile
  warning here instead of a session that fails to validate its catalog.
  """
  @behaviour Lemieux.Tool.Configured
  alias Ixway.Ask.{Loop, Tools}
  alias Lemieux.Tool.Descriptor
  defstruct [:definition, :host]

  @type t :: %__MODULE__{definition: map(), host: pid()}

  @doc """
  Binds exactly the published read-only tools to one question's scope —
  `get_content` among them only when `content: true` (ADR-0138),
  `page_context` only when `context: true` (ADR-0141), and the settings
  tools and `toolset:` as `Ixway.Ask.Tools.definitions/1` decides them.
  """
  @spec for_question(pid(), opts :: keyword()) :: [struct()]
  def for_question(host, opts \\ []) do
    Enum.map(Tools.definitions(opts), fn definition ->
      Descriptor.new(%__MODULE__{definition: definition, host: host},
        runtime: %{"max_output_bytes" => 65_536, "concurrency" => %{"class" => "exclusive"}}
      )
    end)
  end

  @impl true
  def name(tool), do: tool.definition["name"]
  @impl true
  def description(tool), do: tool.definition["description"]
  @impl true
  def schema(tool), do: tool.definition["input_schema"]
  @impl true
  def read_only?(_tool), do: true

  @impl true
  def run(tool, args, context) do
    case Loop.execute(tool.host, name(tool), args, context.call_id) do
      {:ok, payload, _meta} -> {:ok, Tools.encode(payload)}
      {:error, message, _meta} -> {:error, message}
    end
  end
end
