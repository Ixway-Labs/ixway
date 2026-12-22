defmodule Ixway.FailingMailAdapter do
  @moduledoc """
  A Swoosh adapter that refuses every delivery, the way a real provider does
  when the API key is wrong or the sender is unverified. Exists so tests can
  prove the account flows survive a broken mailer — the failure that used to
  crash registration *after* committing the account row.
  """
  use Swoosh.Adapter

  @impl true
  def deliver(_email, _config), do: {:error, {418, %{"message" => "refused on purpose"}}}
end
