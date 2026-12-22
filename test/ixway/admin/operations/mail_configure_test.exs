defmodule Ixway.Admin.Operations.MailConfigureTest do
  @moduledoc """
  `mail.configure` (ADR-0281 decision 5): the mail provider, sender, domain
  and the provider credential's secret reference, as one fenced change that
  names the host receiving sign-in links and never carries a key.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations.{MailConfigure, SettingChange}
  alias Ixway.ChangeLogFixtures
  alias Ixway.Commands
  alias Ixway.Operator.{Secrets, Settings, SettingsCache}
  alias Ixway.Operator.SettingChange, as: ChangeRow

  @keys ~w(mailer.adapter mailer.api_key_secret mailer.domain mailer.from)

  setup do
    cached = Enum.flat_map(@keys, &:ets.lookup(SettingsCache.table(), &1))
    mailer = Application.get_env(:ixway, Ixway.Mailer)
    from = Application.get_env(:ixway, :mailer_from)
    Enum.each(@keys, &:ets.delete(SettingsCache.table(), &1))

    on_exit(fn ->
      Enum.each(@keys, &:ets.delete(SettingsCache.table(), &1))
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
      Application.put_env(:ixway, Ixway.Mailer, mailer)

      if from,
        do: Application.put_env(:ixway, :mailer_from, from),
        else: Application.delete_env(:ixway, :mailer_from)
    end)

    secret = "mail-w8-#{System.unique_integer([:positive])}"
    {:ok, _} = Secrets.put(%{name: secret, purpose: "provider", value: "re_w8_synthetic_value"})
    %{secret: secret}
  end

  defp args(f, overrides \\ %{}) do
    Map.merge(
      %{
        "adapter" => "resend",
        "from" => "Ixway <login@example.com>",
        "api_key_secret" => f.secret
      },
      overrides
    )
  end

  defp params(f, overrides \\ %{}) do
    {:ok, params} = MailConfigure.cast(args(f, overrides))
    params
  end

  test "kind, tier and a closed input schema" do
    assert MailConfigure.kind() == "mail.configure"
    assert MailConfigure.tier() == 2
    assert MailConfigure.input_schema()["additionalProperties"] == false
    refute "log" in MailConfigure.input_schema()["properties"]["adapter"]["enum"]
  end

  describe "cast/1" do
    test "maps fields to their settings", f do
      assert {:ok, %{"settings" => settings}} = MailConfigure.cast(args(f))

      assert settings == %{
               "mailer.adapter" => "resend",
               "mailer.from" => "Ixway <login@example.com>",
               "mailer.api_key_secret" => f.secret
             }
    end

    test "refuses a key in place of a secret name, without repeating it", f do
      for raw <- ["re_LiveKey123456789", "SG.abcdefghijklmnop", "xkeysib-0123456789abcdef"] do
        assert {:error, message} = MailConfigure.cast(args(f, %{"api_key_secret" => raw}))
        assert message =~ "request_credential_entry"
        refute message =~ raw
      end

      assert {:error, message} = MailConfigure.cast(%{"api_key" => "re_live"})
      assert message =~ "never carries"
      refute message =~ "re_live"
    end

    test "refuses unknown fields, log and development adapters, and bad addresses", f do
      assert {:error, message} = MailConfigure.cast(%{"smtp_host" => "mail.example.com"})
      assert message =~ "Unknown field"

      for adapter <- ~w(log local test) do
        assert {:error, message} = MailConfigure.cast(%{"adapter" => adapter})
        assert message =~ "not available to a plan"
      end

      assert {:error, _} = MailConfigure.cast(args(f, %{"from" => "not an address"}))
      assert {:error, _} = MailConfigure.cast(args(f, %{"domain" => "https://x"}))
      assert {:error, _} = MailConfigure.cast(%{})
    end
  end

  test "permitted? is the mail settings' authority, without assurance", f do
    for role <- ~w(owner operator),
        do: assert(MailConfigure.permitted?(unassured(role), params(f)), role)

    for role <- ~w(member finance analyst security_admin),
        do: refute(MailConfigure.permitted?(unassured(role), params(f)), role)
  end

  test "setting.change still refuses the secret reference" do
    assert SettingChange.exclusion("mailer.api_key_secret") == :secret
    assert {:error, _} = SettingChange.cast(%{"key" => "mailer.api_key_secret", "value" => "x"})
  end

  describe "describe/2" do
    test "names the provider host, the credential sent there and fences every key", f do
      assert {:ok, row} = MailConfigure.describe(unassured("operator"), params(f))
      assert row.label == "Configure mail"
      assert row.egress == ["api.resend.com"]
      assert row.after =~ "Resend" or row.after =~ "resend"
      assert Map.keys(row.fence) == @keys
      text = Enum.join(row.consequences, " ")
      assert text =~ "api.resend.com"
      assert text =~ "sign-in link"
      assert text =~ "The key stored as #{f.secret} is sent to api.resend.com"
      refute inspect(row) =~ "re_w8_synthetic_value"
    end

    test "says MAILER_API_KEY wins when the environment sets it", f do
      System.put_env("MAILER_API_KEY", "re_env_value")
      on_exit(fn -> System.delete_env("MAILER_API_KEY") end)

      assert {:ok, row} = MailConfigure.describe(unassured("operator"), params(f))
      assert Enum.join(row.consequences, " ") =~ "MAILER_API_KEY"
      refute inspect(row) =~ "re_env_value"
    end

    test "refuses a secret that is not stored, and mailgun without a domain", f do
      assert {:error, message} =
               MailConfigure.describe(
                 unassured("operator"),
                 params(f, %{"api_key_secret" => "no-such-mail-secret"})
               )

      assert message =~ "not a stored secret"

      assert {:error, message} =
               MailConfigure.describe(unassured("operator"), params(f, %{"adapter" => "mailgun"}))

      assert message =~ "domain"

      assert {:ok, %{egress: ["api.mailgun.net"]}} =
               MailConfigure.describe(
                 unassured("operator"),
                 params(f, %{"adapter" => "mailgun", "domain" => "mg.example.com"})
               )
    end

    test "refuses a setting the environment sets", f do
      System.put_env("MAILER_ADAPTER", "log")
      on_exit(fn -> System.delete_env("MAILER_ADAPTER") end)

      assert {:error, message} = MailConfigure.describe(unassured("operator"), params(f))
      assert message =~ "MAILER_ADAPTER"
    end

    test "a managed installation refuses every mail field", f do
      owner = unassured("owner")
      managed()

      assert {:error, message} = MailConfigure.describe(owner, params(f))
      assert message =~ "managed by your host"

      assert {:error, message} =
               MailConfigure.describe(owner, params(f) |> only("mailer.from"))

      assert message =~ "managed by your host"
    end
  end

  describe "apply/3" do
    test "writes each setting with source mcp, linked to the applying plan", f do
      owner = user_fixture(%{role: "owner"})
      scope = Scope.for_user(owner)
      {:ok, %{fence: fence}} = MailConfigure.describe(scope, params(f))

      {plan, result} =
        ChangeLogFixtures.in_plan(owner, fn ->
          checked(scope, fn -> MailConfigure.apply(scope, params(f), fence) end)
        end)

      assert {:ok, %{summary: summary}} = result
      refute summary =~ "re_w8_synthetic_value"
      assert Settings.value!("mailer.adapter") == "resend"
      assert Settings.value!("mailer.api_key_secret") == f.secret

      rows = Repo.all(from c in ChangeRow, where: c.plan_id == ^plan.id)

      assert Enum.sort(Enum.map(rows, & &1.setting_key)) ==
               ~w(mailer.adapter mailer.api_key_secret mailer.from)

      assert Enum.all?(rows, &(&1.source == "mcp" and &1.changed_by_id == owner.id))
    end

    test "is refused without fresh assurance, and nothing changes", f do
      owner = user_fixture(%{role: "owner"})
      {:ok, %{fence: fence}} = MailConfigure.describe(Scope.for_user(owner), params(f))
      token_scope = %{Scope.for_user(owner) | auth_session_id: nil}

      assert {:error, message} =
               checked(token_scope, fn -> MailConfigure.apply(token_scope, params(f), fence) end)

      assert message =~ "sign-in"
      refute Settings.value!("mailer.api_key_secret") == f.secret
      refute Repo.exists?(from c in ChangeRow, where: c.setting_key == "mailer.adapter")
    end

    test "is refused when any mail setting moved after planning, and writes nothing", f do
      scope = owner_scope()
      {:ok, %{fence: fence}} = MailConfigure.describe(scope, params(f))

      {:ok, _} =
        Settings.put_checked(scope, "mailer.domain", "moved.example.com", fence["mailer.domain"])

      assert {:error, message} =
               checked(scope, fn -> MailConfigure.apply(scope, params(f), fence) end)

      assert message =~ "mailer.domain changed after this plan was made"
      refute Settings.value!("mailer.api_key_secret") == f.secret
    end

    test "is refused on a managed installation", f do
      scope = owner_scope()
      {:ok, %{fence: fence}} = MailConfigure.describe(scope, params(f))
      managed()

      assert {:error, message} = MailConfigure.apply(scope, params(f), fence)
      assert message =~ "managed by your host"
    end
  end

  defp only(%{"settings" => settings}, key),
    do: %{"settings" => Map.take(settings, [key])}

  defp managed do
    previous = Application.get_env(:ixway, Ixway.Installation)
    Application.put_env(:ixway, Ixway.Installation, mode: :managed)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ixway, Ixway.Installation, previous),
        else: Application.delete_env(:ixway, Ixway.Installation)
    end)
  end

  defp owner_scope, do: user_fixture(%{role: "owner"}) |> Scope.for_user()

  defp unassured(role),
    do: %{Scope.for_user(user_fixture(%{role: role})) | auth_session_id: nil}

  defp checked(scope, fun), do: Commands.run(scope, fn _ -> true end, fun, fn -> :refused end)
end
