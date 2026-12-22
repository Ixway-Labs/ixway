defmodule IxwayWeb.Plugs.GatewayUsageTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Keys, Registry, UsagePolicy}
  alias Ixway.Observe.{UsageReceipts, Writer}

  defmodule Permit do
    @behaviour UsagePolicy
    def reserve(request), do: {:ok, %{"request" => request.request_id, "user" => request.user_id}}
    def release(_), do: :ok
    def management(_, _), do: {:error, :disabled}
  end

  setup do
    previous =
      for module <- [Ixway.Gateway, UsagePolicy, UsageReceipts],
          do: {module, Application.get_env(:ixway, module)}

    Application.put_env(:ixway, UsagePolicy, provider: Permit)
    Application.put_env(:ixway, UsageReceipts, enabled: true)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "usage",
          dialect: :anthropic,
          engine: :cloud,
          base_url: StubProvider.start(),
          auth: :none,
          models: ["claude-usage"],
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Ixway.Observe.sync()

      for {module, config} <- previous do
        if config,
          do: Application.put_env(:ixway, module, config),
          else: Application.delete_env(:ixway, module)
      end

      Registry.reload()
    end)

    pid =
      start_supervised!(
        {Bandit, plug: IxwayWeb.Plugs.Gateway, scheme: :http, ip: :loopback, port: 0}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    %{url: "http://127.0.0.1:#{port}/v1/messages"}
  end

  test "real HTTP dispatch delivers server custody and its local permit to the atomic outbox", %{
    url: url
  } do
    user = user_fixture(%{role: "owner"})
    {:ok, key, token} = Keys.create_key(Ixway.Access.scope(user), %{name: "measured-custody"})
    Keys.warm_cache()

    response =
      Req.post!(url,
        headers: [{"x-api-key", token}],
        retry: false,
        json: %{
          model: "claude-usage",
          max_tokens: 16,
          messages: [%{role: "user", content: "hello"}],
          user: "forged-user"
        }
      )

    assert response.status == 200
    Ixway.Observe.sync()
    assert [%{"payload" => payload}] = UsageReceipts.pending()
    assert payload["user_id"] == user.id
    assert payload["key_id"] == key.id
    assert payload["permit"] == %{"request" => payload["id"], "user" => user.id}
    assert payload["complete"]
    assert payload["input_tokens"] > 0
    assert payload["output_tokens"] > 0
    refute payload["internal"]
    assert is_binary(Writer.chain_id())
  end
end
