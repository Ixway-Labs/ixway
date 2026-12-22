defmodule IxwayWeb.RoutingReplayTest do
  @moduledoc """
  Gateway › Routing › a profile › Draft replay (ADR-0249 decision 5),
  over decisions the real router recorded for a shadow `Stage` profile: two
  error loops that Stage would escalate and a settled turn it would not.

  `async: false`: it reloads the gateway registry and the pricing ETS.
  """

  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias Ixway.Gateway.{Keys, Registry, Router, RoutingDecision}
  alias Ixway.Operator.{Connections, SettingsCache}
  alias Ixway.Pricing.{PriceRow, Table}
  alias Ixway.Repo

  @name "ixway/replay"
  @fast %{"backend" => "replay-local", "model" => "fast"}
  @smart %{"backend" => "replay-local", "model" => "smart"}

  setup :register_and_log_in_owner

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    saved = :ets.lookup(SettingsCache.table(), "gateway.topology")

    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    :ets.delete(SettingsCache.table(), "gateway.topology")
    Registry.reload()

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      Enum.each(saved, &:ets.insert(SettingsCache.table(), &1))
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      Table.refresh()
    end)

    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "replay-local",
                 "models" => "fast,smart",
                 "engine" => "local",
                 "dialect" => "openai_chat",
                 "base_url" => "http://localhost:1",
                 "auth" => "none"
               },
               nil
             )

    assert {:ok, _} =
             Connections.save_models(
               [
                 %{"backend" => "replay-local", "model" => "fast", "class" => "standard"},
                 %{"backend" => "replay-local", "model" => "smart", "class" => "frontier"}
               ],
               nil
             )

    put_profile(%{
      "strategy" => %{
        "module" => "Ixway.Gateway.Routing.Stage",
        "opts" => %{"capable" => "frontier", "efficient" => "standard"}
      }
    })

    seed_prices()
    {:ok, key, _token} = Keys.create_key(%{name: "replay-#{System.unique_integer([:positive])}"})

    for {body, age} <- [{edits_landing(), 300}, {error_loop(), 200}, {error_loop(), 100}],
        do: seed_decision(key, body, age)

    :ok
  end

  test "the profile editor links to the board, which leads with the caveat", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/configure/routing?" <> URI.encode_query(profile: @name))

    view |> element("#routing-profile-replay") |> render_click()
    assert_patch(view, "/configure/routing?profile=ixway%2Freplay&replay=500")
    render_async(view)

    html = render(view)
    caveat = :binary.match(html, "routing-replay-caveat")
    stats = :binary.match(html, "routing-replay-stats")
    assert elem(caveat, 0) < elem(stats, 0)

    assert has_element?(view, "#routing-replay-caveat", "cannot say whether answers")

    # Saved and in Shadow: declared order, so nothing switches.
    assert has_element?(view, "#routing-replay-shadow")
    assert has_element?(view, "#routing-replay-switched", "0")
    assert has_element?(view, "#routing-replay", "No unsaved change")
  end

  test "a staged Enforced draft shows where the strategy would send requests", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/configure/routing?" <> URI.encode_query(profile: @name))

    view
    |> form("#routing-profile-form", profile: %{mode: "enforce"})
    |> render_change()

    view |> element("#routing-profile-replay") |> render_click()
    render_async(view)

    assert has_element?(view, "#routing-replay", "Your unsaved draft")
    assert has_element?(view, "#routing-replay-switched", "2")
    assert has_element?(view, "#routing-replay-switches", "replay-local / smart")
    # The capable model is ten times the price: a cost change, priced models only.
    assert has_element?(view, "#routing-replay-cost", "+$")

    # The slider re-scores from what was read: no recorded score clears 0.99.
    view
    |> form("#routing-replay-threshold-form", %{threshold: "0.99"})
    |> render_change()

    assert has_element?(view, "#routing-replay-switched", "0")

    # One request explained.
    [request | _rest] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#replay-try-request option")
      |> LazyHTML.attribute("value")
      |> Enum.reject(&(&1 == ""))

    view |> form("#routing-replay-try-form", %{request: request}) |> render_change()
    assert has_element?(view, "#routing-replay-tried", "Live sent it to")
    assert has_element?(view, "#routing-replay-tried", "Why:")
  end

  test "an External profile says it cannot be replayed instead of showing numbers", %{conn: conn} do
    put_profile(%{
      "name" => "ixway/external",
      "strategy" => %{
        "module" => "Ixway.Gateway.Routing.External",
        "opts" => %{"route_id" => "replay-test"}
      }
    })

    {:ok, view, _html} =
      live(
        conn,
        "/configure/routing?" <> URI.encode_query(profile: "ixway/external", replay: "500")
      )

    assert has_element?(view, "#routing-replay-not-replayable", "cannot be replayed")
    refute has_element?(view, "#routing-replay-stats")
  end

  test "the window is the address, and the replay events are admitted as reads", %{conn: conn} do
    {:ok, view, _html} =
      live(conn, "/configure/routing?" <> URI.encode_query(profile: @name, replay: "100"))

    render_async(view)
    assert has_element?(view, "#routing-replay-window-100[aria-current]")

    render_hook(view, "replay_try", %{"request" => Ecto.UUID.generate()})
    refute render(view) =~ "Your current permissions"
  end

  ## Fixtures

  defp put_profile(overrides) do
    profile =
      Map.merge(
        %{
          "name" => @name,
          "capability" => "standard",
          "targets" => [@fast, @smart],
          "mode" => "shadow",
          "pin" => false
        },
        overrides
      )

    assert {:ok, _} = Connections.put_profile(%{"original" => nil, "profile" => profile}, nil)
  end

  defp seed_prices do
    rows =
      for {model, input, output} <- [{"fast", "1.00", "2.00"}, {"smart", "10.00", "20.00"}],
          {usage_type, rate} <- [{"input", input}, {"output", output}] do
        %{
          id: Ecto.UUID.generate(),
          pattern: model,
          usage_type: usage_type,
          usd_per_million: Decimal.new(rate),
          effective_from: ~U[2020-01-01 00:00:00Z],
          provenance: "catalog",
          inserted_at: DateTime.utc_now(:second),
          updated_at: DateTime.utc_now(:second)
        }
      end

    Repo.insert_all(PriceRow, rows)
    :ok = Table.refresh()
  end

  defp seed_decision(key, body, age) do
    session = "replay-#{System.unique_integer([:positive])}"
    assert {:ok, decision} = Router.route(@name, session_id: session, parsed_body: body)
    unique = System.unique_integer([:positive])

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(Ecto.UUID.generate()),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: session,
        session_source: "client_header",
        resolved_model: "fast",
        backend_id: "replay-local",
        ingress_dialect: "anthropic",
        status: "ok",
        requested_at: DateTime.add(DateTime.utc_now(), -age, :second),
        usage: %{"input_tokens" => 1_000, "output_tokens" => 100},
        cost_usd: Decimal.new("0.0012"),
        request_class: "main",
        in_thread: true,
        unpriced: false,
        interrupted: false,
        policy_source: "test",
        routing_decision: RoutingDecision.to_map(decision),
        idempotency_key: :crypto.hash(:sha256, "replay-#{unique}"),
        chain_id: "replay-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "replay-row-#{unique}"),
        hash_version: 1,
        first_block_hash: :crypto.hash(:sha256, "replay-block-#{unique}"),
        inserted_at: DateTime.utc_now()
      }
    ])
  end

  defp result_block(text) do
    %{
      "role" => "user",
      "content" => [%{"type" => "tool_result", "tool_use_id" => "t", "content" => text}]
    }
  end

  defp use_block(name) do
    %{
      "role" => "assistant",
      "content" => [%{"type" => "tool_use", "id" => "t", "name" => name, "input" => %{}}]
    }
  end

  defp error_loop do
    calls =
      Enum.flat_map(1..5, fn _ ->
        [use_block("Bash"), result_block("Traceback (most recent call last):\n  ValueError")]
      end)

    %{"model" => @name, "messages" => calls}
  end

  defp edits_landing do
    %{
      "model" => @name,
      "messages" => [
        use_block("Edit"),
        result_block("ok"),
        use_block("Edit"),
        result_block("====== 5 passed in 0.12s ======")
      ]
    }
  end
end
