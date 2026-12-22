defmodule Ixway.Client.DiscoveryTest do
  use ExUnit.Case, async: true

  alias Ixway.Client.Discovery

  defmodule TestTransport do
    @behaviour Ixway.Client.Discovery.Transport

    @impl true
    def get(endpoint, path, credential, test_pid) do
      send(test_pid, {:get, endpoint, path, credential})

      case path do
        "/.well-known/ixway" ->
          {:ok, 200,
           %{
             "product" => "ixway",
             "version" => "2026.8.0",
             "contract_version" => "1",
             "models_url" => "/v1/models",
             "ingress_dialects" => %{"anthropic" => %{}, "responses" => %{}}
           }}

        "/v1/models" ->
          {:ok, 200,
           %{
             "ixway_client" => %{
               "default_profile" => %{"id" => "all", "status" => "available"},
               "batches" => %{"enabled" => true}
             },
             "data" => [
               %{"id" => "all", "ixway_ingress_dialects" => ~w(anthropic responses)},
               %{"id" => "anthropic-only", "ixway_ingress_dialects" => ~w(anthropic)}
             ]
           }}
      end
    end
  end

  test "filters the authenticated catalogue without inference" do
    assert {:ok, result} =
             Discovery.check("https://ixway.example/", "ixk_secret",
               dialect: :responses,
               expect_model: "all",
               transport: {TestTransport, self()}
             )

    assert result.compatible_models == ["all"]
    assert result.contract_version == "1"
    assert result.default_model == "all"
    assert result.client_policy["batches"]["enabled"]
    assert [%{"id" => "all"}] = result.models
    assert_receive {:get, "https://ixway.example", "/.well-known/ixway", nil}
    assert_receive {:get, "https://ixway.example", "/v1/models", "ixk_secret"}
    refute inspect(result) =~ "ixk_secret"
  end

  defmodule HostileTransport do
    @behaviour Ixway.Client.Discovery.Transport

    @impl true
    def get(_endpoint, "/.well-known/ixway", _credential, models_url) do
      {:ok, 200,
       %{
         "product" => "ixway",
         "models_url" => models_url,
         "ingress_dialects" => %{"anthropic" => %{}}
       }}
    end

    def get(_endpoint, path, credential, _models_url) do
      send(self(), {:models_fetch, path, credential})
      {:ok, 200, %{"data" => []}}
    end
  end

  test "refuses a descriptor models_url other than /v1/models without sending the key" do
    for url <- ["@attacker.example/v1/models", "/v1/other", "https://attacker.example/", 1] do
      assert {:error, {:invalid_contract, :models_url}} =
               Discovery.check("https://ixway.example", "ixk_secret",
                 transport: {HostileTransport, url}
               )

      refute_received {:models_fetch, _path, _credential}
    end
  end

  test "an absent or null models_url means /v1/models" do
    for url <- [nil, "/v1/models"] do
      assert {:ok, _result} =
               Discovery.check("https://ixway.example", "ixk_secret",
                 transport: {HostileTransport, url}
               )

      assert_received {:models_fetch, "/v1/models", "ixk_secret"}
    end
  end

  test "fails closed when the expected model is not compatible" do
    assert {:error, {:model_not_compatible, "missing"}} =
             Discovery.check("https://ixway.example", "ixk_secret",
               dialect: "responses",
               expect_model: "missing",
               transport: {TestTransport, self()}
             )
  end

  test "rejects unsafe endpoints and missing model authority before transport" do
    assert {:error, :invalid_endpoint} =
             Discovery.check("https://user:secret@ixway.example", "ixk_secret",
               transport: {TestTransport, self()}
             )

    assert {:error, :model_key_required} =
             Discovery.check("https://ixway.example", "", transport: {TestTransport, self()})

    refute_receive {:get, _, _, _}
  end
end
