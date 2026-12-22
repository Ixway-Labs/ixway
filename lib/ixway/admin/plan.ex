defmodule Ixway.Admin.Plan do
  @moduledoc """
  A saved control-MCP plan: typed operations that a harness proposed and a
  person approves in the browser (ADR-0281 decision 5).

  The row is immutable except for its decision. A database trigger refuses
  edits to the operations, digest or holder, and any change once the plan is
  decided.

  Each entry in `operations` is `%{"kind", "params", "description"}`. The
  description is the before/after row captured at planning, fence included,
  so the approval page can show exactly what was proposed. `digest` covers
  the kinds, params and descriptions. Approval rebuilds the descriptions
  against current state and applies only if the digest matches.

  `outcome` records what happened: per-operation summaries on apply, or the
  reason on failure (`"stale"`, `"refused"`, …). It never holds a reveal.
  """
  use Ecto.Schema

  @statuses ~w(proposed applied rejected expired failed)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "mcp_plans" do
    belongs_to :user, Ixway.Accounts.User
    belongs_to :token, Ixway.MCP.Token
    field :token_revision, :integer
    field :client, :string
    field :title, :string
    field :tier, :integer
    field :operations, {:array, :map}
    field :digest, :string
    field :status, :string, default: "proposed"
    field :expires_at, :utc_datetime
    field :decided_at, :utc_datetime
    belongs_to :decided_by, Ixway.Accounts.User
    field :outcome, :map
    timestamps(type: :utc_datetime)
  end

  @doc "Plan statuses, matching the CHECK constraint."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses
end
