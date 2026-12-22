defmodule Ixway.Docs.EnvironmentVariablesTest do
  @moduledoc """
  Every environment variable `priv/runtime.exs` reads is documented on the
  public site's environment variables page (`docs/site/environment-variables.md`)
  or is a settings-catalogue variable, whose table `mix ixway.docs.reference`
  generates. A variable that is deliberately not public names itself below.
  """

  use ExUnit.Case, async: true

  alias Ixway.Operator.Settings

  @page "docs/site/environment-variables.md"

  # Read by priv/runtime.exs but not documented publicly, each with its reason.
  @not_public %{
    "IXWAY_INSTALLATION_ID" => "managed installations only",
    "IXWAY_AUTHORITY_EPOCH" => "managed installations only",
    "IXWAY_PLACEMENT_GENERATION" => "managed installations only",
    "IXWAY_MANAGED_SETTINGS" => "managed installations only",
    "IXWAY_MANAGEMENT_PORTAL_URL" => "managed installations only",
    "IXWAY_MANAGEMENT_PORTAL_ORIGIN" => "managed installations only",
    "IXWAY_CLOUD_ORIGIN" => "managed installations only",
    "IXWAY_BILLING_MODE" => "hosted billing",
    "IXWAY_BILLING_GRANTS" => "hosted billing",
    "IXWAY_OIDC_LOCAL_HTTP" => "ignored in production; development fixtures only"
  }

  defp runtime_variables do
    "priv/runtime.exs"
    |> File.read!()
    |> String.split("\n")
    |> Enum.reject(&String.starts_with?(String.trim_leading(&1), "#"))
    |> Enum.join("\n")
    |> then(&Regex.scan(~r/System\.(?:get_env|fetch_env!?)\("([A-Z][A-Z0-9_]+)"/, &1))
    |> Enum.map(fn [_call, name] -> name end)
    |> Enum.uniq()
  end

  test "the runtime reads variables at all, so the scan is not vacuous" do
    assert length(runtime_variables()) > 30
  end

  test "every runtime variable is documented, generated from a setting, or named as not public" do
    page = File.read!(@page)
    settings = MapSet.new(Settings.environment_variables())

    undocumented =
      Enum.reject(runtime_variables(), fn name ->
        Map.has_key?(@not_public, name) or MapSet.member?(settings, name) or
          page =~ "`#{name}`"
      end)

    assert undocumented == [],
           "Document these in #{@page}, or add them to @not_public with a reason: " <>
             Enum.join(undocumented, ", ")
  end

  test "nothing named as not public is also documented" do
    page = File.read!(@page)
    assert Enum.filter(Map.keys(@not_public), &(page =~ "`#{&1}`")) == []
  end
end
