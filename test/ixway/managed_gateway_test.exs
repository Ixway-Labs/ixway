defmodule Ixway.ManagedGatewayTest do
  @moduledoc """
  A managed customer owns their gateway configuration field by field
  (ADR-0252 decisions 3 to 5): a supported backend and a routing profile
  save; a non-shipped module, a host credential, host infrastructure or a
  private destination is refused at the settings persistence boundary, by a
  raw context call as well as a checked one.
  """

  use Ixway.DataCase, async: false

  import Ixway.OIDCFixtures

  alias Ixway.Accounts.Scope
  alias Ixway.Egress.Finch, as: EgressFinch
  alias Ixway.EgressGuard.{StrictTCP, TCP}
  alias Ixway.EgressResolverStub
  alias Ixway.Gateway.Registry
  alias Ixway.ManagedPolicy
  alias Ixway.Operator.{Connections, GatewayConfig, Setting, Settings, SettingsCache}

  @topology "gateway.topology"
  @judges "routing.system_one.profiles"

  setup do
    previous_policy = Application.get_env(:ixway, ManagedPolicy, [])
    previous_gateway = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Application.put_env(:ixway, ManagedPolicy, previous_policy)
      Application.put_env(:ixway, Ixway.Gateway, previous_gateway)
      Enum.each([@topology, @judges, "routing.profiles"], &SettingsCache.delete/1)
      Registry.reload()
    end)

    EgressResolverStub.install()
    EgressResolverStub.answer("models.example.com", [{8, 8, 8, 8}])
    EgressResolverStub.answer("internal.example.com", [{10, 0, 0, 7}])

    {_f, _user, binding} = external_user_fixture()
    {_, authenticated} = external_session_fixture(binding)
    %{scope: Scope.for_user(authenticated)}
  end

  defp backend(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "customer-anthropic",
        "provider" => "anthropic",
        "auth" => %{"type" => "api_key", "secret" => "customer-anthropic-key"},
        "models" => ["claude-sonnet-4-5"]
      },
      overrides
    )
  end

  defp profile(strategy) do
    %{
      "name" => "ixway/customer-default",
      "targets" => [%{"backend" => "customer-anthropic", "model" => "claude-sonnet-4-5"}],
      "capability" => "standard",
      "mode" => "enforce",
      "pin" => false
    }
    |> then(&if(strategy, do: Map.put(&1, "strategy", strategy), else: &1))
  end

  defp topology(backends, intents),
    do: %{"backends" => backends, "intents" => intents}

  defp refused!(document) do
    assert {:error, message} = Settings.put(@topology, document)
    assert message =~ "Managed by your host"
    assert {:error, ^message} = Settings.persist(@topology, document, nil, "provisioner")
    refute Repo.get(Setting, @topology)
    message
  end

  describe "a customer owns their backends and routing profiles" do
    test "a supported backend and a routing profile save through the checked path", f do
      document =
        topology([backend()], [
          profile(%{"module" => "Ixway.Gateway.Routing.Stage", "opts" => %{}})
        ])

      assert {:ok, %{source: :store}} =
               Settings.put_checked(f.scope, @topology, document, Settings.revision(@topology))

      assert {:ok, saved} = Registry.backend("customer-anthropic")
      assert saved.provider == :anthropic
    end

    test "a self-hosted engine at a public HTTPS address saves", f do
      document =
        topology(
          [
            backend(%{
              "id" => "customer-vllm",
              "provider" => nil,
              "dialect" => "openai_chat",
              "engine" => "vllm",
              "base_url" => "https://models.example.com",
              "auth" => "none",
              "models" => ["qwen3-32b"]
            })
          ],
          []
        )

      assert {:ok, _} =
               Settings.put_checked(f.scope, @topology, document, Settings.revision(@topology))
    end

    test "routing.profiles and the re-authentication policy are customer settings", f do
      assert {:ok, _} =
               Settings.put_checked(
                 f.scope,
                 "routing.profiles",
                 %{
                   "customer-anthropic/claude-sonnet-4-5" => %{
                     "ttft_ms" => 400,
                     "output_tps" => 60,
                     "source_ref" => "customer measurement"
                   }
                 },
                 Settings.revision("routing.profiles")
               )

      assert ManagedPolicy.setting_owner("security.require_mfa_for_authority_roles") == :customer
    end
  end

  describe "the host's fields refuse at the persistence boundary" do
    test "a strategy module this installation does not ship" do
      message =
        refused!(topology([backend()], [profile(%{"module" => "Ixway.RoutingTestStrategy"})]))

      assert message =~ "routing profile ixway/customer-default"
      assert message =~ "does not ship"
    end

    test "a strategy's client option, which names a module" do
      external = %{
        "module" => "Ixway.Gateway.Routing.External",
        "opts" => %{
          "route_id" => "customer",
          "client" => "Ixway.Gateway.Routing.External.Client.Stub"
        }
      }

      assert refused!(topology([backend()], [profile(external)])) =~ "client"
    end

    test "a host credential, by environment reference or by provider default" do
      for auth <- [%{"type" => "api_key", "env" => "ANTHROPIC_API_KEY"}, "provider"] do
        refused!(topology([backend(%{"auth" => auth})], []))
      end

      refused!(
        topology(
          [
            backend(%{
              "credentials" => [
                %{
                  "id" => "one",
                  "models" => ["claude-sonnet-4-5"],
                  "auth" => %{"type" => "api_key", "env" => "HOST_KEY"}
                }
              ]
            })
          ],
          []
        )
      )

      refused!(
        topology(
          [backend(%{"provider_options" => %{"anthropic_version" => %{"$env" => "HOST_VALUE"}}})],
          []
        )
      )
    end

    test "a destination that is not public HTTPS, including a name that resolves privately" do
      for url <- [
            "https://10.0.0.7",
            "https://169.254.169.254",
            "https://[::1]:8443",
            "http://models.example.com",
            "https://internal.example.com",
            "https://localhost:11434"
          ] do
        message =
          refused!(
            topology(
              [
                backend(%{
                  "id" => "customer-engine",
                  "provider" => nil,
                  "dialect" => "openai_chat",
                  "engine" => "vllm",
                  "base_url" => url,
                  "auth" => "none",
                  "models" => ["qwen3-32b"]
                })
              ],
              []
            )
          )

        assert message =~ "base_url"
      end
    end

    test "host infrastructure: telemetry and capacity groups" do
      for field <- [%{"telemetry" => %{"enabled" => true}}, %{"resource_group" => "host-gpus"}] do
        assert [refusal] =
                 ManagedPolicy.Gateway.refusals(
                   @topology,
                   topology([backend(field)], []),
                   %{},
                   :static
                 )

        assert refusal =~ "is the host's infrastructure"
      end
    end

    test "a backend's forwarding policy is the host's" do
      assert [refusal] =
               ManagedPolicy.Gateway.refusals(
                 @topology,
                 topology([backend(%{"forwarding" => %{"deny_query" => []}})], []),
                 %{},
                 :static
               )

      assert refusal =~ "backend customer-anthropic: forwarding is the host's forwarding policy"
    end

    test "a provider type outside the shipped list" do
      refute "not-a-provider" in ManagedPolicy.Gateway.shipped_providers()

      assert ManagedPolicy.Gateway.refusals(
               @topology,
               topology([backend(%{"provider" => "not-a-provider"})], []),
               %{},
               :static
             ) != []
    end

    test "the provider editor's own write path is the same boundary" do
      assert {:error, message} =
               Connections.add_provider(
                 %{
                   "id" => "customer-engine",
                   "dialect" => "openai_chat",
                   "base_url" => "https://internal.example.com",
                   "auth" => "none",
                   "models" => "qwen3-32b"
                 },
                 nil
               )

      assert inspect(message) =~ "Managed by your host"
      refute Repo.get(Setting, @topology)
    end
  end

  describe "the host's own values" do
    test "a backend the host seeded passes unchanged and refuses a change", f do
      seeded = %{
        id: "host-anthropic",
        provider: :anthropic,
        auth: {:api_key, {:env, "HOST_ANTHROPIC_KEY"}},
        models: ["claude-sonnet-4-5"]
      }

      Application.put_env(
        :ixway,
        Ixway.Gateway,
        Keyword.put(previous_gateway(), :backends, [seeded])
      )

      host = GatewayConfig.configured_document()["backends"] |> hd()

      document = topology([host, backend()], [])

      assert {:ok, _} =
               Settings.put_checked(f.scope, @topology, document, Settings.revision(@topology))

      changed = put_in(host, ["auth", "env"], "ANOTHER_HOST_KEY")

      assert {:error, message} =
               Settings.put_checked(
                 f.scope,
                 @topology,
                 topology([changed, backend()], []),
                 Settings.revision(@topology)
               )

      assert message =~ "backend host-anthropic: auth"
    end

    test "a stored document that fails the check never becomes effective" do
      stored = topology([backend()], [profile(%{"module" => "Ixway.RoutingTestStrategy"})])
      Repo.insert!(%Setting{key: @topology, value: %{"value" => stored}})
      SettingsCache.refresh(@topology)

      assert {:ok, %{source: :default, value: %{}}} = Settings.resolve(@topology)
      assert Settings.current_values([@topology])[@topology] == %{}
    end
  end

  describe "System One judges" do
    defp judge(overrides) do
      Map.merge(
        %{
          "provider" => "endpoint",
          "model" => "judge-1",
          "base_url" => "https://models.example.com",
          "residency" => "cloud",
          "credential" => %{"secret" => "customer-judge-key"}
        },
        overrides
      )
    end

    test "a customer judge with a stored secret and a public endpoint saves", f do
      assert {:ok, _} =
               Settings.put_checked(
                 f.scope,
                 @judges,
                 %{"customer" => judge(%{})},
                 Settings.revision(@judges)
               )
    end

    test "a private endpoint or a host credential is refused" do
      for profile <- [
            judge(%{"base_url" => "https://internal.example.com"}),
            judge(%{"credential" => %{"env" => "HOST_JUDGE_KEY"}}),
            # Omitting the credential inherits the default, which reads the host's environment.
            Map.delete(
              judge(%{"provider" => "typesafe", "base_url" => "https://api.typesafe.ai"}),
              "credential"
            )
          ] do
        assert {:error, message} = Settings.put(@judges, %{"customer" => profile})
        assert message =~ "judge customer"
      end

      refute Repo.get(Setting, @judges)
    end
  end

  describe "the connection-time check" do
    setup do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)
      on_exit(fn -> :gen_tcp.close(listener) end)
      %{port: port}
    end

    test "a saved customer host that rebinds to a private address is refused as it connects", f do
      EgressResolverStub.answer("rebind.example.com", [{8, 8, 8, 8}])

      document =
        topology(
          [
            backend(%{
              "id" => "customer-engine",
              "provider" => nil,
              "dialect" => "openai_chat",
              "engine" => "vllm",
              "base_url" => "https://rebind.example.com",
              "auth" => "none",
              "models" => ["qwen3-32b"]
            })
          ],
          []
        )

      assert {:ok, _} =
               Settings.put_checked(f.scope, @topology, document, Settings.revision(@topology))

      assert "rebind.example.com" in ManagedPolicy.customer_hosts()

      EgressResolverStub.answer("rebind.example.com", [{127, 0, 0, 1}])

      assert {:error, :eacces} =
               :gen_tcp.connect(~c"rebind.example.com", f.port, tcp_module: TCP)

      # Through Mint, as a Finch pool connects, TLS included.
      assert {:error, %Mint.TransportError{reason: :eacces}} =
               Mint.HTTP.connect(:https, "rebind.example.com", f.port,
                 transport_opts: EgressFinch.conn_opts()[:transport_opts]
               )
    end

    test "every other host resolves as it always did", f do
      assert {:ok, socket} =
               :gen_tcp.connect(~c"localhost", f.port, tcp_module: TCP)

      :gen_tcp.close(socket)
    end

    test "a dedicated client checks a host not yet saved", f do
      EgressResolverStub.answer("unsaved.example.com", [{127, 0, 0, 1}])

      assert {:error, :eacces} =
               :gen_tcp.connect(~c"unsaved.example.com", f.port, tcp_module: StrictTCP)
    end

    test "both egress pools carry the check" do
      assert EgressFinch.conn_opts()[:transport_opts][:tcp_module] == TCP

      assert ReqLLM.Application.get_finch_config()[:pools][:default][:conn_opts][:transport_opts][
               :tcp_module
             ] == TCP
    end
  end

  describe "a topology import" do
    test "applies the customer-owned fields and reports the rest as refused", f do
      document =
        topology(
          [
            backend(%{
              "auth" => %{"type" => "api_key", "env" => "ANTHROPIC_API_KEY"},
              "provider_options" => %{"anthropic_version" => %{"$env" => "HOST_VALUE"}}
            }),
            backend(%{"id" => "foreign", "provider" => "not-a-provider"})
          ],
          [profile(%{"module" => "Ixway.RoutingTestStrategy"})]
        )

      assert {:ok, %{source: :store}, refused} =
               Settings.import_topology(f.scope, document, Settings.revision(@topology))

      assert Enum.any?(refused, &(&1 =~ "customer-anthropic: auth"))
      assert Enum.any?(refused, &(&1 =~ "customer-anthropic: provider_options"))
      assert Enum.any?(refused, &(&1 =~ "foreign: provider"))
      assert Enum.any?(refused, &(&1 =~ "ixway/customer-default: strategy"))

      %{"value" => saved} = Repo.get!(Setting, @topology).value
      assert [%{"id" => "customer-anthropic"} = kept] = saved["backends"]
      assert kept["provider_options"] in [nil, %{}, []]
      assert kept["auth"] == "none"
      assert [%{"name" => "ixway/customer-default"} = intent] = saved["intents"]
      assert intent["strategy"] == nil
    end
  end

  defp previous_gateway, do: Application.get_env(:ixway, Ixway.Gateway, [])
end
