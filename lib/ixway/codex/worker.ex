defmodule Ixway.Codex.Worker do
  @moduledoc "Off-path account synchronization and banked-reset redemption on Oban."
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 55, fields: [:worker, :args]]

  alias Ixway.Codex.Accounts

  @impl true
  def perform(%Oban.Job{args: %{"account_id" => id, "reset_demand" => demand}}),
    do: Accounts.redeem_reset(id, demand)

  def perform(%Oban.Job{args: %{"account_id" => id}}) do
    Accounts.sync(id)
    :ok
  end

  def perform(_) do
    for a <- Accounts.list(), a.state not in ["paused", "revoked", "reauth_required"] do
      %{"account_id" => a.id} |> new() |> Oban.insert()
    end

    :ok
  end
end
