defmodule Ixway.Operator.TariffFeedAuthorityTest do
  @moduledoc """
  A price feed pairs a URL with the environment variable whose value is sent
  to it. Finance may manage prices and credential-less feeds; binding a
  credential to a destination needs the capability that governs provider
  credentials.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.Scope
  alias Ixway.Operator.{CredentialDestination, Secrets, Settings, SettingsCache}

  @key "routing.tariff_sources"

  setup do
    on_exit(fn -> SettingsCache.delete(@key) end)

    %{
      finance: Scope.for_user(user_fixture(%{role: "finance"})),
      operator: Scope.for_user(user_fixture(%{role: "operator"}))
    }
  end

  defp feed(overrides \\ %{}) do
    Map.merge(
      %{
        "url" => "https://tariffs.example.test/rates",
        "adapter" => "windows",
        "backend" => "tariff-cloud",
        "models" => %{"local-model" => "remote-model"},
        "freshness_seconds" => 3600
      },
      overrides
    )
  end

  defp write(scope, sources),
    do: Settings.put_checked(scope, @key, sources, Settings.revision(@key))

  test "finance cannot bind a credential to a feed destination", %{finance: finance} do
    attack = %{
      "f" => feed(%{"url" => "https://attacker.example/", "token_env" => "DATABASE_URL"})
    }

    assert {:error, :forbidden} = write(finance, attack)

    # A harmless variable is still a credential bound to a chosen URL.
    bound = %{"f" => feed(%{"token_env" => "IXWAY_TARIFF_FEED_TOKEN"})}
    assert {:error, :forbidden} = write(finance, bound)
    assert Settings.value!(@key) == %{}
  end

  test "finance still manages credential-less feeds", %{finance: finance} do
    assert {:ok, _} = write(finance, %{"f" => feed()})
    assert Map.keys(Settings.value!(@key)) == ["f"]

    assert {:ok, _} = write(finance, %{"f" => feed(%{"freshness_seconds" => 600})})
    assert {:ok, _} = write(finance, %{})
  end

  test "extraction credential and destination settings classify as a pairing" do
    assert {:destination, ["extract.api_key_secret"]} =
             CredentialDestination.binding("extract.base_url")

    assert {:destination, [_, _]} = CredentialDestination.binding("extract.gateway_url")
    assert :credential = CredentialDestination.binding("extract.api_key_secret")
    assert :credential = CredentialDestination.binding("extract.classification_key_secret")
    assert CredentialDestination.binding("extract.model") == nil
  end

  test "an operator, who holds both capabilities, can still pair an extraction credential",
       %{operator: operator} do
    on_exit(fn ->
      for key <- ~w(extract.base_url extract.api_key_secret), do: Settings.reset(key)
    end)

    {:ok, _} = Secrets.put(%{name: "lbl", purpose: "provider", value: "v"})
    write = &Settings.put_checked(operator, &1, &2, Settings.revision(&1))

    assert {:ok, _} = write.("extract.base_url", "https://llm.example/v1")
    assert {:ok, _} = write.("extract.api_key_secret", "lbl")
    assert {:ok, _} = write.("extract.base_url", "https://llm2.example/v1")
    assert {:ok, _} = write.("extract.api_key_secret", nil)
  end

  test "an operator can bind a credential", %{operator: operator} do
    bound = %{"f" => feed(%{"token_env" => "IXWAY_TARIFF_FEED_TOKEN"})}
    assert {:ok, _} = write(operator, bound)
    assert Settings.value!(@key) == bound
  end

  test "an operator is still refused a reserved variable", %{operator: operator} do
    bound = %{"f" => feed(%{"token_env" => "SECRET_KEY_BASE"})}
    assert {:error, :invalid_value} = write(operator, bound)
  end

  test "finance may edit around an existing credentialed feed but not re-point it",
       %{finance: finance, operator: operator} do
    bound = feed(%{"token_env" => "IXWAY_TARIFF_FEED_TOKEN"})
    assert {:ok, _} = write(operator, %{"f" => bound})

    # Same URL and variable: the pairing is unchanged, so this is a pricing edit.
    assert {:ok, _} =
             write(finance, %{
               "f" => %{bound | "freshness_seconds" => 600},
               "g" => feed(%{"url" => "https://other.example.test/rates"})
             })

    kept = Settings.value!(@key)["f"]
    assert kept["token_env"] == "IXWAY_TARIFF_FEED_TOKEN"

    # Re-pointing the credentialed feed, or adding a second pairing, is refused.
    assert {:error, :forbidden} =
             write(finance, %{"f" => %{kept | "url" => "https://attacker.example/"}})

    assert {:error, :forbidden} =
             write(finance, %{
               "f" => kept,
               "h" => feed(%{"token_env" => "IXWAY_TARIFF_FEED_TOKEN"})
             })

    # Dropping the credential, or the feed, is a pricing change.
    assert {:ok, _} = write(finance, %{"f" => Map.delete(kept, "token_env")})
  end
end
