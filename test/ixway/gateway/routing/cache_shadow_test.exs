defmodule Ixway.Gateway.Routing.CacheShadowTest do
  use ExUnit.Case, async: false

  alias Ixway.Gateway.Intent
  alias Ixway.Gateway.Routing.{CacheEvidence, CacheShadow}

  @cold %{backend: "cache-cold", model: "gpt-5.5"}
  @warm %{backend: "cache-warm", model: "gpt-5.5"}

  setup do
    CacheEvidence.reset()
    on_exit(&CacheEvidence.reset/0)
    :ok
  end

  test "only complete, same-tenant settled usage influences shadow order and replays" do
    CacheEvidence.record_batch([
      row("owner", "session", @warm, 750),
      row("other", "session", @cold, 900),
      row("owner", "different", @cold, 800),
      %{
        row("owner", "session", @cold, 850)
        | completed_at: DateTime.add(DateTime.utc_now(), -3_600)
      },
      %{row("owner", "session", @cold, 700) | status: "upstream_error"}
    ])

    context = %{virtual_key_id: "owner", session_id: "session"}

    assert {:ranked, [@warm, @cold], replay} =
             CacheShadow.rank(context, [@cold, @warm], [])

    assert replay.verdict == "observed_activity"
    assert Jason.encode!(replay) =~ "cache_shadow"
    recorded = replay |> Jason.encode!() |> Jason.decode!()

    assert {:ranked, [@warm, @cold], _} =
             CacheShadow.replay(recorded, context, [@cold, @warm], [])

    assert {:ranked, [@cold, @warm], empty} =
             CacheShadow.rank(
               %{virtual_key_id: "unknown", session_id: "session"},
               [@cold, @warm],
               []
             )

    assert empty.fallback == "no_recent_activity"

    assert CacheShadow.replay(
             %{recorded | "scores" => [hd(recorded["scores"]), hd(recorded["scores"])]},
             context,
             [@cold, @warm],
             []
           ) == :fallback
  end

  test "cache evidence strategy cannot be configured for enforcement" do
    base = %{
      name: "ixway/cache-shadow",
      capability: :standard,
      targets: [@cold, @warm],
      strategy: {CacheShadow, []}
    }

    assert %Intent{mode: :shadow} = Intent.from_config!(base)

    assert_raise ArgumentError, ~r/cannot enforce routing/, fn ->
      Intent.from_config!(Map.put(base, :mode, :enforce))
    end
  end

  defp row(owner, session, target, read) do
    %{
      virtual_key_id: owner,
      session_id: session,
      backend_id: target.backend,
      resolved_model: target.model,
      status: "ok",
      http_status: 200,
      completed_at: DateTime.utc_now(),
      interrupted: false,
      usage: %{"cache_read_tokens" => read, "cache_write_tokens" => 0}
    }
  end
end
