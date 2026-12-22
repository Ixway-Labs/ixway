defmodule Ixway.Operator.RouteTariffsTest do
  # A new route tariff has no default coverage. It used to start as Tokens
  # only, which never yields a request total, so a declarer who left it alone
  # got a tariff that priced nothing.
  use ExUnit.Case, async: true

  alias Ixway.Operator.RouteTariffs

  defp params(coverage) do
    RouteTariffs.defaults()
    |> Map.merge(%{
      "source" => "contract-42",
      "effective_from" => "2026-10-01T00:00:00Z",
      "input" => "15",
      "output" => "75",
      "coverage" => coverage
    })
  end

  test "a new tariff starts with no coverage chosen" do
    assert RouteTariffs.defaults()["coverage"] == ""
  end

  test "a tariff is refused until its coverage is chosen" do
    assert {:error, _reason} = RouteTariffs.proposal(params(""))
    assert {:error, _reason} = RouteTariffs.proposal(Map.delete(params(""), "coverage"))
  end

  test "either coverage, once chosen, is kept" do
    for coverage <- ~w(tokens request) do
      assert {:ok, %{"coverage" => ^coverage}} = RouteTariffs.proposal(params(coverage))
    end
  end
end
