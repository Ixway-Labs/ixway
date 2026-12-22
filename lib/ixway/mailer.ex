defmodule Ixway.Mailer do
  @moduledoc "Delivers Ixway account and operator mail through the configured Swoosh adapter."

  use Swoosh.Mailer, otp_app: :ixway
end
