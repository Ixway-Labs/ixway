defmodule Ixway.Observe.Extract.Backend.HTTPCredentialsTest do
  use Ixway.DataCase, async: false

  alias Ixway.Observe.Extract.Backend.HTTP
  alias Ixway.Operator.{Secrets, Settings}

  @keys ~w(extract.base_url extract.api_key_secret extract.gateway_url
           extract.gateway_key_secret)

  setup do
    original = Application.get_env(:ixway, Ixway.Observe.Extract)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Observe.Extract, original || [])
      Enum.each(@keys, &Settings.reset/1)
    end)

    :ok
  end

  defp stored_key(name, purpose, value) do
    {:ok, _} = Secrets.put(%{name: name, purpose: purpose, value: value})
    {:ok, _} = Settings.put("extract.api_key_secret", name)
  end

  test "a provider-purpose secret is the labeling key" do
    {:ok, _} = Settings.put("extract.base_url", "https://llm.example/v1")
    stored_key("labeling-key", "provider", "provider-value")

    assert HTTP.config(:api_key) == "provider-value"
  end

  test "an export secret named as the labeling key is never resolved" do
    {:ok, _} = Settings.put("extract.base_url", "https://llm.example/v1")
    {:ok, _} = Secrets.put(%{name: "was-provider", purpose: "provider", value: "first"})
    {:ok, _} = Settings.put("extract.api_key_secret", "was-provider")
    {:ok, _} = Secrets.put(%{name: "was-provider", purpose: "export", value: "export-value"})

    refute HTTP.config(:api_key)
  end

  test "a credential is not handed to a plain-http remote endpoint, a local one still gets it" do
    stored_key("labeling-key", "provider", "provider-value")
    Application.put_env(:ixway, Ixway.Observe.Extract, base_url: "http://gpu-box.lan:11434/v1")
    refute HTTP.config(:api_key)
    assert HTTP.config(:base_url) == "http://gpu-box.lan:11434/v1"

    Application.put_env(:ixway, Ixway.Observe.Extract, base_url: "http://localhost:11434/v1")
    assert HTTP.config(:api_key) == "provider-value"

    Application.put_env(:ixway, Ixway.Observe.Extract, base_url: "https://llm.example/v1")
    assert HTTP.config(:api_key) == "provider-value"
  end

  test "keys the deployment supplies keep going to its plain-http endpoint" do
    Application.put_env(:ixway, Ixway.Observe.Extract,
      base_url: "http://gpu-box.lan:11434/v1",
      api_key: "deployment-key",
      remote_gateway_url: "http://gw.lan:4000",
      gateway_key: "deployment-gateway-key"
    )

    assert HTTP.config(:api_key) == "deployment-key"
    assert HTTP.config(:gateway_key) == "deployment-gateway-key"
  end

  test "a stored destination other than the deployment's does not receive the deployment key" do
    Application.put_env(:ixway, Ixway.Observe.Extract,
      base_url: "https://deployment.example/v1",
      api_key: "deployment-key"
    )

    assert HTTP.config(:api_key) == "deployment-key"

    {:ok, _} = Settings.put("extract.base_url", "https://deployment.example/v1/")
    assert HTTP.config(:api_key) == "deployment-key"

    {:ok, _} = Settings.put("extract.base_url", "https://other.example/v1")
    refute HTTP.config(:api_key)

    # A vault secret chosen next to the new destination still authenticates.
    stored_key("labeling-key", "provider", "provider-value")
    assert HTTP.config(:api_key) == "provider-value"
  end

  test "a remote plain-http endpoint with no credential is left alone" do
    Application.put_env(:ixway, Ixway.Observe.Extract, base_url: "http://gpu-box.lan:11434/v1")
    assert HTTP.config(:base_url) == "http://gpu-box.lan:11434/v1"
    refute HTTP.config(:api_key)
  end
end
