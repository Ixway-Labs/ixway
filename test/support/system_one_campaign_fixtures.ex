defmodule Ixway.SystemOneCampaignFixtures do
  @moduledoc false
  import ExUnit.Callbacks
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Key, Registry, Router, RoutingDecision}
  alias Ixway.Gateway.Routing.SystemOne.{Cache, CampaignCache}
  alias Ixway.Observe.{RawCapture, RequestRecord}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Repo
  alias Ixway.Routing.Intelligence.{Campaigns, Config}

  def setup_campaign(options \\ []) do
    old_config = Application.get_env(:ixway, Ixway.Gateway)
    old_setting = :ets.lookup(SettingsCache.table(), Config.setting())
    snapshot = Registry.snapshot()

    on_exit(fn ->
      Ixway.Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, old_config)
      Registry.restore(snapshot)
      :ets.delete(SettingsCache.table(), Config.setting())
      Enum.each(old_setting, &:ets.insert(SettingsCache.table(), &1))
      CampaignCache.replace([])
      Cache.reset()
    end)

    pid =
      start_supervised!(
        {Bandit,
         plug:
           {Keyword.get(options, :stub, Ixway.SystemOneStub),
            Keyword.put(Keyword.get(options, :stub_options, []), :owner, self())},
         port: 0,
         ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    targets = [%{backend: "fixture", model: "efficient"}, %{backend: "fixture", model: "capable"}]

    {:ok, profile} =
      Config.profile(
        Map.merge(
          %{
            "provider" => "endpoint",
            "base_url" => "http://127.0.0.1:#{port}",
            "model" => "fixture-1",
            "credential" => nil,
            "residency" => "local",
            "rates" => %{"input" => "0.042", "output" => "0", "source" => "test"},
            "cards" =>
              Enum.map(
                targets,
                &%{"backend" => &1.backend, "model" => &1.model, "description" => "Arithmetic"}
              )
          },
          Keyword.get(options, :profile, %{})
        )
      )

    {:ok, _} = Settings.put(Config.setting(), %{"judge" => profile})

    config = [
      backends: [
        %{
          id: "fixture",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "http://127.0.0.1:1",
          auth: :none,
          models: ["efficient", "capable"]
        }
      ],
      declared_capabilities: [
        %{backend: "fixture", model: "efficient", class: :standard, capabilities: [:completion]},
        %{backend: "fixture", model: "capable", class: :frontier, capabilities: [:completion]}
      ],
      intents: [
        %{
          name: "ixway/campaign",
          capability: :standard,
          mode: :enforce,
          pin: Keyword.get(options, :pin, false),
          targets: targets,
          strategy: Keyword.get(options, :strategy, {Ixway.Gateway.Routing.Declared, []})
        }
      ]
    ]

    Application.put_env(:ixway, Ixway.Gateway, config)
    :ok = Registry.reload()
    {:ok, intent} = Registry.intent("ixway/campaign")

    {:ok, campaign} =
      Campaigns.create(
        Map.merge(
          %{
            "intent" => intent.name,
            "profile" => "judge",
            "purpose" => "answer",
            "fraction" => 0.5
          },
          Keyword.get(options, :campaign, %{})
        ),
        nil
      )

    key =
      Repo.insert!(%Key{
        name: "campaign-key",
        custody_kind: "system",
        project_id: Project.default_id(),
        key_hash: :crypto.strong_rand_bytes(32)
      })

    Cache.ready(Process.whereis(Ixway.Gateway.Routing.SystemOne.Cache))

    %{campaign: campaign, intent: intent, profile: profile, key: key}
  end

  def body, do: %{"messages" => [%{"role" => "user", "content" => "What is two plus two?"}]}

  def route(context, session, options \\ []) do
    Router.route(
      context.intent.name,
      Keyword.merge(
        [
          session_id: session,
          virtual_key_id: context.key.id,
          key_role: nil,
          parsed_body: body(),
          routing_features: %{}
        ],
        options
      )
    )
  end

  def request(context, session, overrides \\ %{}) do
    {:ok, decision} = route(context, session)
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    attrs = %{
      id: id,
      virtual_key_id: context.key.id,
      project_id: context.key.project_id,
      session_id: session,
      session_source: "client_header",
      status: "ok",
      http_status: 200,
      ingress_dialect: "anthropic",
      stream: false,
      requested_at: now,
      upstream_started_at: now,
      first_byte_at: now,
      completed_at: now,
      inserted_at: now,
      resolved_model: decision.selected.model,
      backend_id: "fixture",
      unpriced: false,
      cost_usd: Decimal.new("0.1"),
      idempotency_key: :crypto.hash(:sha256, id),
      chain_id: id,
      chain_seq: 1,
      row_hash: :crypto.hash(:sha256, id),
      routing_decision: decision |> RoutingDecision.to_map() |> Jason.encode!() |> Jason.decode!()
    }

    row = Repo.insert!(struct!(RequestRecord, Map.merge(attrs, overrides)))

    Repo.insert!(%RawCapture{
      gateway_request_id: id,
      method: "POST",
      path: "/v1/messages",
      inserted_at: now,
      request_body: Jason.encode!(body()),
      response_body:
        Jason.encode!(%{
          "role" => "assistant",
          "stop_reason" => "end_turn",
          "content" => [%{"type" => "text", "text" => "Five."}]
        })
    })

    row
  end
end
