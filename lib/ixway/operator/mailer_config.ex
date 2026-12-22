defmodule Ixway.Operator.MailerConfig do
  @moduledoc """
  Applies the persisted mail-delivery settings to Swoosh.

  The provider API key remains either environment-owned or an encrypted
  credential reference. It never enters the ordinary settings table.
  """

  alias Ixway.Mailer.OperatorMailbox
  alias Ixway.Operator.{Secrets, Settings}

  @adapters %{
    "local" => Swoosh.Adapters.Local,
    "log" => OperatorMailbox,
    "resend" => Swoosh.Adapters.Resend,
    "brevo" => Swoosh.Adapters.Brevo,
    "postmark" => Swoosh.Adapters.Postmark,
    "sendgrid" => Swoosh.Adapters.Sendgrid,
    "mailgun" => Swoosh.Adapters.Mailgun,
    "test" => Swoosh.Adapters.Test
  }

  @doc "Resolves the active mail adapter from the operator settings and deployment configuration."
  @spec current_adapter() :: String.t()
  def current_adapter do
    configured = Application.get_env(:ixway, Ixway.Mailer, [])[:adapter]

    adapter_name(configured)
  end

  @doc "Identifies an adapter from an effective Swoosh configuration."
  @spec adapter_name(module()) :: String.t()
  def adapter_name(configured) do
    Enum.find_value(@adapters, "log", fn {name, module} ->
      if configured == module, do: name
    end)
  end

  @doc "Whether this adapter hands mail to a supported external provider."
  @spec external_delivery?(module() | nil) :: boolean()
  def external_delivery?(adapter), do: adapter_name(adapter) not in ~w(local log test)

  @doc "Returns the display name and address used as the sender for outgoing mail."
  @spec current_from() :: String.t()
  def current_from do
    case Application.get_env(:ixway, :mailer_from, {"Ixway", "ixway@localhost"}) do
      {"", address} -> address
      {name, address} -> "#{name} <#{address}>"
      address when is_binary(address) -> address
    end
  end

  @doc "Applies the effective stored/environment layers for subsequent deliveries."
  @spec apply() :: :ok
  def apply do
    adapter = Map.fetch!(@adapters, Settings.value!("mailer.adapter"))

    config =
      [adapter: adapter]
      |> put_provider_key()
      |> put_mailgun_domain(adapter)

    Application.put_env(:ixway, Ixway.Mailer, config)
    Application.put_env(:ixway, :mailer_from, parse_from(Settings.value!("mailer.from")))
    :ok
  end

  # A deployment-owned environment credential remains authoritative. When it
  # is absent, resolve the UI-managed reference from protected ETS.
  defp put_provider_key(config) do
    case System.get_env("MAILER_API_KEY") do
      value when is_binary(value) and value != "" ->
        Keyword.put(config, :api_key, value)

      _unset ->
        case secret("mailer.api_key_secret") do
          {:ok, value} -> Keyword.put(config, :api_key, value)
          :error -> config
        end
    end
  end

  defp put_mailgun_domain(config, Swoosh.Adapters.Mailgun) do
    case Settings.value!("mailer.domain") do
      value when is_binary(value) and value != "" -> Keyword.put(config, :domain, value)
      _unset -> config
    end
  end

  defp put_mailgun_domain(config, _adapter), do: config

  defp secret(setting_key) do
    case Settings.value!(setting_key) do
      name when is_binary(name) and name != "" -> Secrets.fetch(name)
      _unset -> :error
    end
  end

  defp parse_from(nil), do: {"Ixway", "ixway@localhost"}

  defp parse_from(value) do
    case Regex.run(~r/\A(.*)<(.+)>\z/, value) do
      [_, name, address] -> {String.trim(name), String.trim(address)}
      nil -> {"Ixway", String.trim(value)}
    end
  end
end
