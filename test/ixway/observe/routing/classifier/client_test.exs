defmodule Ixway.Observe.Routing.Classifier.ClientTest do
  use ExUnit.Case, async: false
  alias Ixway.Gateway.Routing.Classifier.Ask
  alias Ixway.Observe.Routing.Classifier.Client
  alias Lemieux.Providers.Scripted

  test "deferred and offline forecasts run one native tool-free request" do
    provider = Scripted.new([Scripted.complete(~s({"p_solve":0.8,"crux":"bounded"}))])

    assert {:ok, %{p_solve: 0.8, crux: "bounded"}} =
             Client.forecast(
               %Ask{opening: "Fix it", latest: "Test it"},
               model: "judge",
               provider: provider,
               prompt: %{text: "Judge the task"},
               card: %{text: "Efficient model"}
             )

    assert [request] = Scripted.requests(provider)
    assert request.tools == []
    assert request.system == "Judge the task"

    assert Enum.any?(
             request.entries,
             &String.contains?(&1.payload["text"] || "", "Efficient model")
           )
  end
end
