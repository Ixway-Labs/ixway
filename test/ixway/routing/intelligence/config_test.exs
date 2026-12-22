defmodule Ixway.Routing.Intelligence.ConfigTest do
  @moduledoc """
  No System One judge vendor is assumed. The setting ships empty, a judge that
  names no provider is an unconfigured endpoint, and naming the hosted vendor
  is one option that fills its own connection fields.
  """
  use ExUnit.Case, async: true

  alias Ixway.Operator.Settings
  alias Ixway.Routing.Intelligence.Config

  test "the judge setting ships with no connection" do
    assert Settings.declared_default(Config.setting()) == {:value, %{}}
  end

  test "the default judge names no endpoint, model or credential" do
    defaults = Config.defaults()

    assert defaults["provider"] == "endpoint"
    assert defaults["model"] == ""
    assert defaults["base_url"] == ""
    assert defaults["credential"] == nil
    refute inspect(defaults) =~ ~r/typesafe|jev/i
  end

  test "a judge that names no endpoint is refused until it does" do
    assert {:error, :invalid_profile} = Config.profile(%{})
    assert {:error, "Invalid System One profile: judge"} = Config.validate(%{"judge" => %{}})

    errors = Config.validation_errors(%{})
    assert errors["base_url"] =~ "endpoint origin"
    assert errors["model"] =~ "model version"

    assert {:ok, profile} =
             Config.profile(%{"model" => "local-judge", "base_url" => "http://127.0.0.1:8080"})

    assert profile["provider"] == "endpoint"
    assert profile["credential"] == nil
  end

  test "the hosted vendor is one option and fills only its own connection fields" do
    assert {:ok, profile} = Config.profile(%{"provider" => "typesafe"})
    assert profile["model"] == "jev-1.13.0"
    assert profile["base_url"] == "https://api.typesafe.ai"
    assert profile["credential"] == %{"env" => "JEV_API_KEY"}
    assert profile["daily_budget_usd"] == Config.defaults()["daily_budget_usd"]

    assert Config.with_defaults(%{"provider" => "cloudflare"})["model"] == ""
  end

  test "capability cards validate without a judge endpoint" do
    card = %{"backend" => "local", "model" => "small", "description" => "Fast and cheap."}

    assert Config.valid_cards?([card])
    refute Config.valid_cards?([card, card])
    refute Config.valid_cards?([Map.delete(card, "description")])
  end
end
