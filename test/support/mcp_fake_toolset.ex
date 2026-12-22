defmodule Ixway.MCP.FakeToolset do
  @moduledoc """
  A test-only control MCP toolset, installed through
  `config :ixway, Ixway.MCP.Registry, toolsets: [...]`.

  Its tools cover each visibility rule (grant scope, required action, none)
  and each result shape (structured, error, oversized).
  """
  @behaviour Ixway.MCP.Toolset

  alias Ixway.MCP.Tool

  @object %{"type" => "object", "additionalProperties" => true}

  @impl true
  def tools do
    [
      %Tool{
        name: "fake_echo",
        title: "Echo",
        description: "Echoes its arguments.",
        input_schema: @object,
        output_schema: %{"type" => "object"},
        grant_scope: :self_read
      },
      %Tool{
        name: "fake_findings",
        description: "Needs the findings grant.",
        input_schema: @object,
        grant_scope: :findings
      },
      %Tool{
        name: "fake_operator",
        description: "Needs operator_read.",
        input_schema: @object,
        grant_scope: :admin_read,
        required_action: :operator_read
      },
      %Tool{
        name: "fake_people",
        description: "Needs people_read in a project the token covers.",
        input_schema: @object,
        grant_scope: :self_read,
        required_action: :people_read
      },
      %Tool{
        name: "fake_fail",
        description: "Always a tool error.",
        input_schema: @object,
        grant_scope: :self_read
      },
      %Tool{
        name: "fake_large",
        description: "Returns more than the cap.",
        input_schema: @object,
        grant_scope: :self_read
      }
    ]
  end

  @impl true
  # A tool that raises, carrying text the caller must never see.
  def call("fake_echo", %{"raise" => message}, _context), do: raise(message)

  def call("fake_echo", args, context),
    do: {:ok, %{"args" => args, "correlation_id" => context.correlation_id}}

  def call("fake_fail", _args, _context), do: {:error, "That did not work; try a shorter window."}

  def call("fake_large", _args, _context),
    do: {:ok, %{"rows" => List.duplicate(String.duplicate("x", 1024), 60)}}

  def call(_name, _args, _context), do: {:ok, %{"ok" => true}}
end
