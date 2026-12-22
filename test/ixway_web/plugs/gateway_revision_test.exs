defmodule IxwayWeb.Plugs.GatewayRevisionTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.Qualification.Contract
  alias IxwayWeb.Plugs.Gateway

  test "approval and dispatch fingerprint every compiled gateway stage" do
    stages =
      :ixway
      |> Application.spec(:modules)
      |> Enum.filter(fn module ->
        module == Gateway or String.starts_with?(Atom.to_string(module), "#{Gateway}.")
      end)
      |> Enum.sort()

    assert Gateway.Upstream in stages
    assert Gateway.Reservation in stages

    revision = Contract.digest(Enum.map(stages, &{&1, &1.module_info(:md5)}))
    assert Gateway.revision() == revision

    conn = Plug.Test.conn(:post, "/v1/chat/completions")
    assert Gateway.Qualification.environment(conn).gateway_revision == revision
  end
end
