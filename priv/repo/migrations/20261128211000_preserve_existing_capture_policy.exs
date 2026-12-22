defmodule Ixway.Repo.Migrations.PreserveExistingCapturePolicy do
  use Ecto.Migration

  def up do
    # An installation with accounts, headless keys, or saved operator settings
    # may have relied on the previous implicit off. Explicit policies win.
    previous_default = Application.get_env(:ixway, Ixway.Gateway, [])[:raw_capture] == true

    execute("""
    INSERT INTO operator_settings (key, value, inserted_at, updated_at)
    SELECT 'gateway.raw_capture', jsonb_build_object('value', #{previous_default}), now(), now()
    WHERE EXISTS (SELECT 1 FROM users)
       OR EXISTS (SELECT 1 FROM virtual_keys)
       OR EXISTS (SELECT 1 FROM operator_settings)
       OR EXISTS (SELECT 1 FROM gateway_requests)
    ON CONFLICT (key) DO NOTHING
    """)
  end

  # Keep the operator's effective privacy choice through a downgrade.
  def down, do: :ok
end
