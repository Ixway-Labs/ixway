defmodule Ixway.Admin.Operations.MailConfigure do
  @moduledoc """
  Configure how sign-in links and account mail are delivered: the email
  provider, sender address, domain and the provider credential's secret
  reference (`mailer.*`, Settings › Instance › Integrations).

  Tier 2: it decides which host receives every sign-in link and which stored
  credential is sent there. See `Ixway.Admin.Operation` and
  `Ixway.Admin.Operations.SettingGroup`.

  The plan may choose only an HTTP provider (`resend`, `brevo`, `postmark`,
  `sendgrid`, `mailgun`). `log` writes sign-in links to the server log, where
  anyone who reads it can sign in as the recipient, and `local` and `test` are
  for development; those stay a person's choice in Configure.

  The credential is named, never carried: `api_key_secret` is a stored
  secret, such as one a credential-entry page created. `MailerConfig` reads it
  with `Ixway.Operator.Secrets.fetch/1`, whatever its purpose, so the entry
  page's `provider` purpose serves. `MAILER_API_KEY`, when set, wins over it,
  and the description says so.

  Authority is the settings' own (`operate_instance`). On a managed
  installation the host owns mail, so every field is refused.
  """
  @behaviour Ixway.Admin.Operation

  alias Ixway.Access
  alias Ixway.Admin.Operations.SettingGroup
  alias Ixway.Operator.Settings

  @fields %{
    "adapter" => "mailer.adapter",
    "from" => "mailer.from",
    "domain" => "mailer.domain",
    "api_key_secret" => "mailer.api_key_secret"
  }
  @keys @fields |> Map.values() |> Enum.sort()
  @hosts %{
    "resend" => "api.resend.com",
    "brevo" => "api.brevo.com",
    "postmark" => "api.postmarkapp.com",
    "sendgrid" => "api.sendgrid.com",
    "mailgun" => "api.mailgun.net"
  }
  @providers %{
    "resend" => "Resend",
    "brevo" => "Brevo",
    "postmark" => "Postmark",
    "sendgrid" => "SendGrid",
    "mailgun" => "Mailgun"
  }
  @domain ~r/\A(?=.{1,253}\z)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}\z/i
  @address ~r/\A[^\s<>@]+@[^\s<>@]+\.[^\s<>@]+\z/

  @impl true
  def kind, do: "mail.configure"

  @impl true
  def tier, do: 2

  @impl true
  def summary,
    do:
      "Configure account mail: provider (resend, brevo, postmark, sendgrid, mailgun), sender, " <>
        "domain and the stored secret holding the provider's API key " <>
        "(request_credential_entry stores one); never pass a key."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "minProperties" => 1,
      "properties" => %{
        "adapter" => %{
          "type" => "string",
          "enum" => Map.keys(@hosts),
          "description" => "The email provider whose HTTP API delivers mail."
        },
        "from" => %{
          "type" => ["string", "null"],
          "description" => "Sender: a bare address or Name <address>, verified with the provider."
        },
        "domain" => %{
          "type" => ["string", "null"],
          "description" => "Sending domain; mailgun requires it, the others ignore it."
        },
        "api_key_secret" => %{
          "type" => ["string", "null"],
          "description" => "Name of the stored secret holding the provider's API key."
        }
      }
    }
  end

  @impl true
  def cast(args) when is_map(args) and map_size(args) > 0 do
    with :ok <- known_fields(args), do: SettingGroup.cast_fields(args, @fields, &cast_field/2)
  end

  def cast(args) when is_map(args),
    do: {:error, "Name at least one of adapter, from, domain or api_key_secret."}

  def cast(_args), do: {:error, "Pass the mail settings as an object."}

  defp known_fields(args) do
    case Map.keys(args) -- Map.keys(@fields) do
      [] ->
        :ok

      unknown ->
        if Enum.any?(unknown, &(&1 in ~w(api_key key token password credential value))),
          do:
            {:error,
             "A plan never carries the mail provider's key. Store it with " <>
               "request_credential_entry and name the secret as api_key_secret."},
          else: {:error, "Unknown field: #{Enum.join(Enum.sort(unknown), ", ")}."}
    end
  end

  defp cast_field("adapter", adapter) when is_map_key(@hosts, adapter), do: {:ok, adapter}

  defp cast_field("adapter", adapter) when adapter in ~w(log local test),
    do:
      {:error,
       "adapter #{adapter} is not available to a plan: log writes sign-in links to the server " <>
         "log, and local and test are for development. Choose it in Settings › Instance › Integrations."}

  defp cast_field("adapter", _adapter),
    do: {:error, "adapter: choose one of #{Enum.join(Enum.sort(Map.keys(@hosts)), ", ")}."}

  defp cast_field("from", nil), do: {:ok, nil}

  defp cast_field("from", from) when is_binary(from) do
    from = String.trim(from)

    address =
      case Regex.run(~r/\A[^<>\r\n]*<([^<>]+)>\z/, from) do
        [_, address] -> String.trim(address)
        nil -> from
      end

    if Regex.match?(@address, address) and not String.contains?(from, ["\r", "\n"]),
      do: SettingGroup.cast_value("from", "mailer.from", from),
      else: {:error, "from is a bare address or Name <address>."}
  end

  defp cast_field("from", _from), do: {:error, "from is a bare address or Name <address>."}

  defp cast_field("domain", nil), do: {:ok, nil}

  defp cast_field("domain", domain) when is_binary(domain) do
    if Regex.match?(@domain, domain),
      do: SettingGroup.cast_value("domain", "mailer.domain", String.downcase(domain)),
      else: {:error, "domain is a DNS name, such as mail.example.com."}
  end

  defp cast_field("domain", _domain),
    do: {:error, "domain is a DNS name, such as mail.example.com."}

  defp cast_field("api_key_secret", value), do: SettingGroup.secret_name("api_key_secret", value)

  @impl true
  def may_plan?(scope), do: permitted?(scope, %{})

  @impl true
  def permitted?(scope, _params) do
    Enum.all?(@keys, fn key ->
      Access.permitted_for?(
        scope,
        Settings.effective_authority(scope, Settings.authority(key)),
        nil
      )
    end)
  end

  @impl true
  def describe(_scope, %{"settings" => changes}) when is_map(changes) and changes != %{} do
    with :ok <- known_keys(changes),
         nil <- SettingGroup.refusal(changes, ["mailer.api_key_secret"], []),
         nil <- incoherent(changes) do
      {before, after_} = SettingGroup.rows(changes)

      {:ok,
       %{
         label: "Configure mail",
         target: "account mail delivery",
         before: before,
         after: after_,
         consequences: consequences(changes),
         fence: SettingGroup.fence(@keys),
         egress: egress(changes)
       }}
    else
      message when is_binary(message) -> {:error, message}
      {:error, message} -> {:error, message}
    end
  end

  def describe(_scope, _params), do: {:error, "Name at least one mail setting."}

  @impl true
  def apply(scope, %{"settings" => changes}, fence) when is_map(changes) and is_map(fence) do
    with :ok <- known_keys(changes),
         nil <- SettingGroup.refusal(changes, ["mailer.api_key_secret"], []),
         nil <- incoherent(changes),
         :ok <- SettingGroup.write(scope, changes, fence) do
      {:ok,
       %{
         summary:
           "Mail settings changed: #{changes |> Map.keys() |> Enum.sort() |> Enum.join(", ")}."
       }}
    else
      message when is_binary(message) -> {:error, message}
      {:error, message} -> {:error, message}
    end
  end

  def apply(_scope, _params, _fence),
    do: {:error, "The plan's fence is not a set of setting revisions."}

  # Params arrive as JSON from storage, so the keys are checked again.
  defp known_keys(changes) do
    if Enum.all?(Map.keys(changes), &(&1 in @keys)),
      do: :ok,
      else: {:error, "This plan names a setting mail.configure does not change."}
  end

  defp incoherent(changes) do
    adapter = SettingGroup.effective(changes, "mailer.adapter")

    if adapter == "mailgun" and SettingGroup.effective(changes, "mailer.domain") in [nil, ""],
      do: "Mailgun needs a sending domain: set domain too."
  end

  defp egress(changes) do
    case Map.fetch(@hosts, SettingGroup.effective(changes, "mailer.adapter")) do
      {:ok, host} -> [host]
      :error -> []
    end
  end

  defp consequences(changes) do
    adapter = SettingGroup.effective(changes, "mailer.adapter")
    secret = SettingGroup.effective(changes, "mailer.api_key_secret")

    Enum.reject(
      [
        delivery(adapter),
        credential(adapter, secret),
        "A change applies to the next delivery. Mail already sent is not affected."
      ] ++ SettingGroup.setting_consequences(changes),
      &is_nil/1
    )
  end

  defp delivery(adapter) when is_map_key(@hosts, adapter),
    do:
      "Sign-in links and account mail go through #{@providers[adapter]}'s HTTP API at " <>
        "#{@hosts[adapter]}, which receives each message, its recipient and the sign-in link in it."

  defp delivery(adapter),
    do:
      "The provider in force is #{adapter}; this plan does not change it, so no mail goes to a " <>
        "provider's API."

  defp credential(adapter, _secret) when not is_map_key(@hosts, adapter), do: nil

  defp credential(adapter, secret) do
    cond do
      System.get_env("MAILER_API_KEY") not in [nil, ""] ->
        "MAILER_API_KEY is set in the deployment's environment and wins over the stored " <>
          "credential reference, so #{@hosts[adapter]} receives that key."

      is_binary(secret) ->
        "The key stored as #{secret} is sent to #{@hosts[adapter]} with every delivery."

      true ->
        "No provider credential is set, so delivery fails until api_key_secret names one."
    end
  end
end
