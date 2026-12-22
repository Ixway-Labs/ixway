defmodule Ixway.Observe.ToolCallOutcome do
  @moduledoc """
  One tool call's outcome as its harness reported it over OTLP logs
  (ADR-0286). Structure only: names, ids, the exit code, `success`, timing and
  an arguments digest, and for an MCP call its server's name and transport
  origin (`stdio`, or a URL origin). Never argument text, output or user
  identity.

  `parent_call_id` is the model's call id of the code-mode program that made
  the call, read from the span tree. `nested_tool_call_id` is the nested row
  it was matched to, when one could be.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "tool_call_outcomes" do
    field :project_id, :binary_id
    field :event_key, :binary
    field :trace_id, :binary
    field :span_id, :binary
    field :call_id, :string
    field :tool_name, :string
    field :conversation_id, :string
    field :seq, :integer
    field :mcp, :boolean, default: false
    field :mcp_server, :string
    field :mcp_server_origin, :string
    field :success, :boolean
    field :exit_code, :integer
    field :duration_ms, :integer
    field :output_truncated, :boolean
    field :arguments_sha256, :binary
    field :parent_call_id, :string
    field :nested_tool_call_id, :binary_id
    field :tool_call_id, :binary_id

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  Whether the reported call failed: its exit code when the output stated one,
  else a `success: false` (the tool did not run, or an MCP server refused),
  else an MCP call's `success: true`. A command with no exit line, such as one
  still running, is unknown.
  """
  @spec error?(map()) :: boolean() | nil
  def error?(%{exit_code: code}) when is_integer(code), do: code != 0
  def error?(%{success: false}), do: true
  def error?(%{success: true, mcp: true}), do: false
  def error?(_outcome), do: nil
end
