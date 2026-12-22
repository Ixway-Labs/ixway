defmodule Ixway.Observe.ContentBridgeCorpusTest do
  @moduledoc """
  The claim under test, on real traffic: content bridging
  **demonstrably improves headerless reconstruction**.

  `Ixway.Observe.ContentBridgeTest` proves the mechanism on a constructed
  scenario, and `IdentityTest`'s `GROUND TRUTH` case pins a corpus that
  contains no bridgeable break at all. Neither of those is the claim. This is:
  a session deliberately recorded with Claude Code 2.1.332
  (`cc-2.1.332-content-bridge`), seeded with **no asserted session id anywhere**, and
  reconstructed twice — once with bridging able to fire and once with its
  threshold raised out of reach.

  The A/B is the point. A single pinned number cannot distinguish "bridging
  helped" from "this corpus was easy", and a claim that content improves
  reconstruction has to be measured against the same corpus without it.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.{ContentBridge, Derive, Session}
  alias Ixway.SessionFixture

  @corpus "cc-2.1.332-content-bridge"

  setup do
    original = Application.get_env(:ixway, ContentBridge, [])
    on_exit(fn -> Application.put_env(:ixway, ContentBridge, original) end)

    {:ok, key, _token} =
      Keys.create_key(%{name: "bridge-corpus-#{System.unique_integer([:positive])}"})

    %{key: key}
  end

  defp reconstruct(key) do
    ids = SessionFixture.seed(@corpus, session_id: nil, virtual_key_id: key.id)

    ids
    |> Map.values()
    |> Enum.each(&Derive.perform(%Oban.Job{args: %{"request_id" => &1}}))

    methods =
      Repo.all(
        from r in "gateway_requests",
          group_by: r.session_method,
          select: {r.session_method, count(r.id)}
      )
      |> Map.new()

    %{
      requests: map_size(ids),
      sessions: Repo.aggregate(Session, :count),
      roots:
        Repo.aggregate(from(r in "gateway_requests", where: is_nil(r.prefix_parent_id)), :count),
      methods: methods
    }
  end

  # Raising the threshold past any block in the corpus is how bridging is
  # switched off without touching the code path — the B arm still runs the
  # finder, it just never finds anything.
  defp disable_bridging do
    Application.put_env(:ixway, ContentBridge, min_bridge_chars: 100_000_000)
  end

  describe "GROUND TRUTH on real traffic" do
    test "bridging reconstructs strictly fewer sessions than the header-free baseline",
         %{key: key} do
      disable_bridging()
      without = reconstruct(key)

      # Same corpus, same key, fresh ledger.
      Repo.delete_all(from(r in "gateway_requests"))
      Repo.delete_all(Session)
      Application.put_env(:ixway, ContentBridge, [])

      with_bridging = reconstruct(key)

      assert with_bridging.requests == without.requests

      assert with_bridging.roots == without.roots,
             "bridging must not change the prefix graph — it only decides what a root joins"

      assert with_bridging.methods["content_bridged"] > 0,
             "the corpus was exported because it contains a bridgeable break; it no longer does"

      assert with_bridging.sessions < without.sessions,
             "content bridging reconstructed #{with_bridging.sessions} session(s) against " <>
               "#{without.sessions} without it — no improvement"
    end

    test "the pinned numbers", %{key: key} do
      # Pinned so a regression is visible as a number rather than as a
      # direction. 15 requests, 4 prefix roots (the 429 probe, the session
      # opener, the main loop and the post-resume request); the last carries an
      # earlier assistant reply from before the resume and joins its
      # conversation instead of opening a fourth session.
      result = reconstruct(key)

      assert result.requests == 15
      assert result.roots == 4
      assert result.methods["content_bridged"] == 1
      assert result.sessions == 3
    end

    test "no request in the corpus asserted a session id", %{key: key} do
      # The whole exercise is worthless if the header snuck back in: `bridged`
      # is the header tier, and its presence would mean this measured
      # something else.
      result = reconstruct(key)

      assert result.methods["bridged"] == nil
    end
  end
end
