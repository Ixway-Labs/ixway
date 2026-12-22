defmodule Ixway.Operator.CredentialDestinationTest do
  use Ixway.DataCase, async: false

  alias Ixway.Operator.{CredentialDestination, Secrets, Settings}

  @keys ~w(metrics.otlp_endpoint metrics.otlp_bearer_secret execution.export_endpoint
           execution.export_bearer_secret extract.base_url extract.api_key_secret
           extract.gateway_url extract.gateway_key_secret extract.classification_key_secret)

  setup do
    on_exit(fn -> Enum.each(@keys, &Settings.reset/1) end)
    :ok
  end

  defp secret(name, purpose, value \\ "synthetic-value") do
    assert {:ok, _} = Secrets.put(%{name: name, purpose: purpose, value: value})
    name
  end

  describe "Secrets.fetch_destination/2" do
    test "resolves only a secret stored for the requested purpose" do
      secret("dest-export", "export", "export-value")
      secret("dest-provider", "provider", "provider-value")
      secret("dest-webhook", "webhook", "webhook-value")

      assert {:ok, "export-value"} = Secrets.fetch_destination("dest-export", "export")
      assert :error = Secrets.fetch_destination("dest-provider", "export")
      assert :error = Secrets.fetch_destination("dest-webhook", "export")
      assert {:ok, "provider-value"} = Secrets.fetch_destination("dest-provider", "provider")
      assert :error = Secrets.fetch_destination("dest-export", "provider")
      assert :error = Secrets.fetch_destination("deployment.anything", "export")
      assert :error = Secrets.fetch_destination("missing", "export")
    end
  end

  describe "insecure?/2" do
    test "refuses a credential over plain http to a non-loopback host only" do
      assert CredentialDestination.insecure?("http://collector.example/v1", true)
      assert CredentialDestination.insecure?("http://10.0.0.5:4318", true)
      assert CredentialDestination.insecure?("HTTP://lan-host:4318", true)

      refute CredentialDestination.insecure?("https://collector.example", true)
      refute CredentialDestination.insecure?("http://localhost:4318", true)
      # Only the literal name is loopback; a subdomain goes through the resolver.
      assert CredentialDestination.insecure?("http://evil.localhost:4318", true)
      refute CredentialDestination.insecure?("http://127.0.0.1:4318", true)
      refute CredentialDestination.insecure?("http://[::1]:4318", true)
      # No credential attached: a local or LAN backend stays usable.
      refute CredentialDestination.insecure?("http://10.0.0.5:4318", false)
      refute CredentialDestination.insecure?("http://lan-host:11434", false)
      refute CredentialDestination.insecure?(nil, true)
    end
  end

  describe "writing the settings" do
    test "a credential setting accepts only a secret of the matching purpose" do
      secret("wrong-purpose", "provider")
      secret("right-purpose", "export")

      assert {:error, message} = Settings.put("metrics.otlp_bearer_secret", "wrong-purpose")
      assert message =~ "export credential"
      refute message =~ "synthetic-value"
      assert {:error, _} = Settings.put("execution.export_bearer_secret", "wrong-purpose")
      assert {:ok, _} = Settings.put("metrics.otlp_bearer_secret", "right-purpose")
      assert {:ok, _} = Settings.put("execution.export_bearer_secret", "right-purpose")
    end

    test "labeling credentials are provider secrets, not export or webhook ones" do
      secret("labeling-export", "export")
      secret("labeling-provider", "provider")

      assert {:error, _} = Settings.put("extract.api_key_secret", "labeling-export")
      assert {:error, _} = Settings.put("extract.gateway_key_secret", "labeling-export")
      assert {:ok, _} = Settings.put("extract.api_key_secret", "labeling-provider")
    end

    test "a secret that is not stored yet is accepted and enforced when read" do
      assert {:ok, _} = Settings.put("metrics.otlp_bearer_secret", "stored-later")
    end

    test "plain http to a remote host is refused while a credential is attached" do
      secret("http-export", "export")
      assert {:ok, _} = Settings.put("metrics.otlp_endpoint", "https://collector.example")
      assert {:ok, _} = Settings.put("metrics.otlp_bearer_secret", "http-export")

      assert {:error, message} = Settings.put("metrics.otlp_endpoint", "http://collector.example")
      assert message =~ "https://"

      # Either order of the pair is closed.
      assert {:ok, _} = Settings.reset("metrics.otlp_bearer_secret")
      assert {:ok, _} = Settings.put("metrics.otlp_endpoint", "http://collector.example")
      assert {:error, _} = Settings.put("metrics.otlp_bearer_secret", "http-export")
    end

    test "loopback http with a credential, and remote http without one, keep working" do
      secret("loop-export", "export")
      secret("loop-provider", "provider")

      assert {:ok, _} = Settings.put("metrics.otlp_endpoint", "http://localhost:4318")
      assert {:ok, _} = Settings.put("metrics.otlp_bearer_secret", "loop-export")

      assert {:ok, _} = Settings.put("extract.base_url", "http://gpu-box.lan:11434/v1")
      assert {:ok, _} = Settings.put("extract.gateway_url", "http://10.0.0.7:4000")
      assert {:error, _} = Settings.put("extract.api_key_secret", "loop-provider")
      assert {:error, _} = Settings.put("extract.gateway_key_secret", "loop-provider")
    end
  end

  describe "provider and judge secret references (standalone)" do
    alias Ixway.Gateway.Backend

    setup do
      on_exit(fn ->
        Settings.reset("gateway.topology")
        Settings.reset("routing.system_one.profiles")
      end)
    end

    test "a backend resolves only a provider-purpose secret" do
      secret("prov-key", "provider", "provider-value")
      secret("hook-key", "webhook", "webhook-value")
      secret("exp-key", "export", "export-value")

      backend = fn name ->
        Backend.from_config!(%{
          id: "b1",
          dialect: :anthropic,
          base_url: "https://example.com",
          auth: {:bearer, {:secret, name}}
        })
      end

      assert {:headers, [{"authorization", "Bearer provider-value"}]} =
               Backend.resolve_auth(backend.("prov-key"))

      for name <- ["hook-key", "exp-key"] do
        assert {:error, {:missing_credential, "b1", {:secret, ^name}}} =
                 Backend.resolve_auth(backend.(name))
      end
    end

    test "a topology cannot newly reference a non-provider secret" do
      secret("hook-key", "webhook")
      secret("prov-key", "provider")

      topology = fn name ->
        %{
          "backends" => [
            %{
              "id" => "b1",
              "dialect" => "anthropic",
              "base_url" => "https://example.com",
              "auth" => %{"type" => "bearer", "secret" => name}
            }
          ]
        }
      end

      assert {:error, message} = Settings.put("gateway.topology", topology.("hook-key"))
      assert message =~ "provider credential"
      assert {:ok, _} = Settings.put("gateway.topology", topology.("prov-key"))
    end

    test "a judge profile cannot newly reference a non-provider secret" do
      secret("hook-key", "webhook")
      profile = %{"p" => %{"credential" => %{"secret" => "hook-key"}}}

      assert {:error, message} =
               CredentialDestination.check_write("routing.system_one.profiles", profile)

      assert message =~ "provider credential"

      secret("prov-key", "provider")

      assert :ok =
               CredentialDestination.check_write("routing.system_one.profiles", %{
                 "p" => %{"credential" => %{"secret" => "prov-key"}}
               })
    end
  end
end
