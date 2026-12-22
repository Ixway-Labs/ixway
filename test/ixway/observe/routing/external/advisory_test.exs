defmodule Ixway.Observe.Routing.External.AdvisoryTest do
  @moduledoc """
  Intents are built as `%Ixway.Gateway.Intent{}` structs and injected into
  the live `Ixway.Gateway.Registry` snapshot, which is why this module is
  not async. The client and most cache assertions use process-local doubles;
  the freshness regression deliberately drives the production monotonic
  cache. `perform/1` also runs a real `ThreadProjector.project/1`, so its
  redact module is configured explicitly here too.
  """

  use Ixway.DataCase, async: false

  alias Ixway.{ExternalAdvisoryStubCache, ExternalAdvisoryStubClient}
  alias Ixway.Gateway.{Intent, Registry}
  alias Ixway.Gateway.Routing.External.Cache
  import Ecto.Query, only: [from: 2]

  alias Ixway.Observe.{Accretion, Agent, ContentBlock, Message, MessageBlock, Session}
  alias Ixway.Observe.Routing.External.{Advisory, ThreadProjector}
  alias Ixway.Observe.Routing.Handoff

  @external_module Ixway.Gateway.Routing.External

  setup do
    original_cache_env = Application.get_env(:ixway, Advisory)
    Application.put_env(:ixway, Advisory, cache: ExternalAdvisoryStubCache)
    Application.put_env(:ixway, ThreadProjector, redact: Ixway.Security.Redact)

    on_exit(fn ->
      if original_cache_env,
        do: Application.put_env(:ixway, Advisory, original_cache_env),
        else: Application.delete_env(:ixway, Advisory)

      Application.delete_env(:ixway, ThreadProjector)
    end)

    :ok
  end

  describe "maybe_schedule/1" do
    test "enqueues for a request resolved through an advisory-External intent" do
      intent_name = unique_intent_name()

      put_intent(
        external_intent(intent_name, call: :advisory, client: ExternalAdvisoryStubClient)
      )

      # Deliberately distinct: the code must key the job by `session_id`
      # (the client-asserted key `context.session_id` reads at lookup time),
      # never by `derived_session_id` (the observation plane's own
      # reconstruction, used only to find the turn to project) — a fixture
      # that set both fields to the same value could not have caught the
      # bug where the enqueue read the wrong one.
      session_id = Ecto.UUID.generate()
      derived_session_id = Ecto.UUID.generate()
      {request_id, turn_id} = seed_touched_turn()

      request = %{
        id: request_id,
        session_id: session_id,
        session_source: "client_header",
        derived_session_id: derived_session_id,
        routing_decision: %{"intent" => intent_name}
      }

      assert Advisory.maybe_schedule(request) == 1

      assert_enqueued(
        worker: Advisory,
        args: %{"session_id" => session_id, "intent" => intent_name, "turn_id" => turn_id}
      )
    end

    test "does not enqueue for a Declared (default-strategy) intent" do
      intent_name = unique_intent_name()
      put_intent(Intent.from_config!(declared_intent_config(intent_name)))

      request = %{
        id: elem(seed_touched_turn(), 0),
        session_id: Ecto.UUID.generate(),
        session_source: "client_header",
        derived_session_id: Ecto.UUID.generate(),
        routing_decision: %{"intent" => intent_name}
      }

      assert Advisory.maybe_schedule(request) == 0
      refute_enqueued(worker: Advisory)
    end

    test "does not enqueue for an inline-External intent" do
      intent_name = unique_intent_name()
      put_intent(external_intent(intent_name, call: :inline, client: ExternalAdvisoryStubClient))

      request = %{
        id: elem(seed_touched_turn(), 0),
        session_id: Ecto.UUID.generate(),
        session_source: "client_header",
        derived_session_id: Ecto.UUID.generate(),
        routing_decision: %{"intent" => intent_name}
      }

      assert Advisory.maybe_schedule(request) == 0
      refute_enqueued(worker: Advisory)
    end

    test "does not enqueue when the request touched no new content" do
      intent_name = unique_intent_name()

      put_intent(
        external_intent(intent_name, call: :advisory, client: ExternalAdvisoryStubClient)
      )

      # A request id nothing accreted under — no Message row names it as
      # `first_request_id`, so there is nothing fresher to project.
      request = %{
        id: Ecto.UUID.generate(),
        session_id: Ecto.UUID.generate(),
        session_source: "client_header",
        derived_session_id: Ecto.UUID.generate(),
        routing_decision: %{"intent" => intent_name}
      }

      assert Advisory.maybe_schedule(request) == 0
      refute_enqueued(worker: Advisory)
    end

    test "does not enqueue for a generated session" do
      intent_name = unique_intent_name()

      put_intent(
        external_intent(intent_name, call: :advisory, client: ExternalAdvisoryStubClient)
      )

      {request_id, _turn_id} = seed_touched_turn()

      request = %{
        id: request_id,
        session_id: Ecto.UUID.generate(),
        session_source: "generated",
        derived_session_id: Ecto.UUID.generate(),
        routing_decision: %{"intent" => intent_name}
      }

      assert Advisory.maybe_schedule(request) == 0
      refute_enqueued(worker: Advisory)
    end

    test "fails loudly when accretion omits session_source" do
      intent_name = unique_intent_name()

      put_intent(
        external_intent(intent_name, call: :advisory, client: ExternalAdvisoryStubClient)
      )

      {request_id, _turn_id} = seed_touched_turn()

      request = %{
        id: request_id,
        session_id: Ecto.UUID.generate(),
        derived_session_id: Ecto.UUID.generate(),
        routing_decision: %{"intent" => intent_name}
      }

      assert_raise KeyError, fn -> Advisory.maybe_schedule(request) end
      refute_enqueued(worker: Advisory)
    end
  end

  describe "maybe_schedule/1 on a request loaded the way accretion loads it" do
    @tag :regression
    test "the real narrow load carries the client-asserted session id the job needs" do
      # The regression this pins: the worker keys its job by
      # `request.session_id`, and `Accretion.load_for_accretion/1` is a
      # narrow `select:` map — every other test here hands `maybe_schedule/1`
      # a hand-built map, so a field missing from that select could only
      # surface as a KeyError in a real derive job. Drive the real load.
      intent_name = unique_intent_name()

      put_intent(
        external_intent(intent_name, call: :advisory, client: ExternalAdvisoryStubClient)
      )

      client_session_id = Ecto.UUID.generate()
      {request_id, turn_id} = seed_touched_turn()

      {1, _} =
        Repo.update_all(
          from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(request_id)),
          set: [
            session_id: client_session_id,
            session_source: "client_header",
            routing_decision: %{"intent" => intent_name}
          ]
        )

      request = Accretion.load_for_accretion(request_id)
      assert request.session_id == client_session_id
      assert request.session_source == "client_header"

      assert Advisory.maybe_schedule(request) == 1

      assert_enqueued(
        worker: Advisory,
        args: %{"session_id" => client_session_id, "intent" => intent_name, "turn_id" => turn_id}
      )
    end
  end

  describe "perform/1" do
    test "no-ops within the rate-limit window without calling the client" do
      intent_name = unique_intent_name()

      put_intent(
        external_intent(intent_name, call: :advisory, client: ExternalAdvisoryStubClient)
      )

      session_id = Ecto.UUID.generate()

      # The production cache writes a monotonic timestamp. Drive that real
      # boundary so this test fails if Advisory compares it to wall-clock
      # time (the two epochs are not interchangeable).
      Application.put_env(:ixway, Advisory, cache: Cache)
      Cache.reset()
      on_exit(&Cache.reset/0)
      Cache.put(session_id, intent_name, %{backend: "econ", model: "model/weak"}, :advisory)

      assert Advisory.perform(job(session_id, intent_name, Ecto.UUID.generate())) == :ok
      assert ExternalAdvisoryStubClient.calls() == []
    end

    test "past the window, calls out and writes the cache on a matched target" do
      intent_name = unique_intent_name()

      put_intent(
        external_intent(intent_name,
          call: :advisory,
          client: ExternalAdvisoryStubClient,
          route_id: "switchyard-route"
        )
      )

      session_id = Ecto.UUID.generate()
      {_request_id, turn_id} = seed_touched_turn()

      ExternalAdvisoryStubCache.seed_lookup(session_id, intent_name, :none)

      ExternalAdvisoryStubClient.seed_result(
        {:ok,
         %{
           selected: %{target: "econ__model_weak", model: "opaque", format: "openai_chat"},
           fallbacks: [],
           response: nil
         }}
      )

      Oban.Testing.with_testing_mode(:inline, fn ->
        %{"session_id" => session_id, "intent" => intent_name, "turn_id" => turn_id}
        |> Advisory.new()
        |> Oban.insert!()
      end)

      assert [{:anthropic_messages, request_body, opts}] = ExternalAdvisoryStubClient.calls()
      assert request_body["model"] == "switchyard-route"
      assert Keyword.get(opts, :client) == ExternalAdvisoryStubClient

      assert ExternalAdvisoryStubCache.last_put(session_id, intent_name) ==
               {%{backend: "econ", model: "model/weak"}, :advisory}
    end

    test "a turn with no stored text is sent from the bytes settlement held" do
      intent_name = unique_intent_name()

      put_intent(
        external_intent(intent_name, call: :advisory, client: ExternalAdvisoryStubClient)
      )

      session_id = Ecto.UUID.generate()
      request_id = Ecto.UUID.generate()
      messages = [%{"role" => "user", "content" => [%{"type" => "text", "text" => "fix it"}]}]
      assert :ok = Handoff.put(%{thread: {:ok, messages}}, request_id)
      on_exit(&Handoff.reset/0)

      ExternalAdvisoryStubCache.seed_lookup(session_id, intent_name, :none)

      ExternalAdvisoryStubClient.seed_result(
        {:ok, %{selected: %{target: "totally-unknown-target"}, fallbacks: [], response: nil}}
      )

      # The turn was never accreted, so storage has nothing to project.
      assert Advisory.perform(job(session_id, intent_name, Ecto.UUID.generate(), request_id)) ==
               :ok

      assert [{_dialect, request_body, _opts}] = ExternalAdvisoryStubClient.calls()
      assert request_body["messages"] == messages
    end

    test "an unmatched target does nothing: :ok, no cache write" do
      intent_name = unique_intent_name()

      put_intent(
        external_intent(intent_name, call: :advisory, client: ExternalAdvisoryStubClient)
      )

      session_id = Ecto.UUID.generate()
      {_request_id, turn_id} = seed_touched_turn()

      ExternalAdvisoryStubCache.seed_lookup(session_id, intent_name, :none)

      ExternalAdvisoryStubClient.seed_result(
        {:ok, %{selected: %{target: "totally-unknown-target"}, fallbacks: [], response: nil}}
      )

      assert Advisory.perform(job(session_id, intent_name, turn_id)) == :ok
      assert ExternalAdvisoryStubCache.last_put(session_id, intent_name) == nil
    end

    test "a client error propagates for Oban's own retry, and writes no cache entry" do
      intent_name = unique_intent_name()

      put_intent(
        external_intent(intent_name, call: :advisory, client: ExternalAdvisoryStubClient)
      )

      session_id = Ecto.UUID.generate()
      {_request_id, turn_id} = seed_touched_turn()

      ExternalAdvisoryStubCache.seed_lookup(session_id, intent_name, :none)
      ExternalAdvisoryStubClient.seed_result({:error, :timeout})

      assert Advisory.perform(job(session_id, intent_name, turn_id)) == {:error, :timeout}
      assert ExternalAdvisoryStubCache.last_put(session_id, intent_name) == nil
    end
  end

  # -- helpers ----------------------------------------------------------

  defp job(session_id, intent_name, turn_id, request_id \\ nil) do
    %Oban.Job{
      args: %{
        "session_id" => session_id,
        "intent" => intent_name,
        "turn_id" => turn_id,
        "request_id" => request_id
      }
    }
  end

  defp unique_intent_name, do: "ixway/advisory-test-#{System.unique_integer([:positive])}"

  defp external_intent(name, opts) do
    %Intent{
      name: name,
      capability: :standard,
      targets: [
        %{backend: "econ", model: "model/weak"},
        %{backend: "prem", model: "model/strong"}
      ],
      strategy: {@external_module, opts},
      mode: :shadow,
      pin: true
    }
  end

  defp declared_intent_config(name) do
    %{
      name: name,
      capability: :standard,
      targets: [%{backend: "econ", model: "model/weak"}]
    }
  end

  # Publishes an intent into the live registry beside the configured ones,
  # restoring the original snapshot on exit — the intent-level twin of how
  # tests inject a backend (see `Ixway.Gateway.ModelCatalogTest`).
  defp put_intent(intent) do
    snapshot = Registry.snapshot()
    :ok = Registry.put_intent(intent)
    on_exit(fn -> Registry.restore(snapshot) end)
    intent
  end

  # A session with one turn whose boundary message this request's id wrote —
  # `Advisory.maybe_schedule/1`'s `latest_touched_turn/1` reads exactly this.
  # The accretion session minted here is deliberately independent of the
  # caller's own `session_id` (used for the Cache/Client side of a test):
  # `Advisory` only needs the request id to find a turn.
  defp seed_touched_turn do
    now = DateTime.utc_now()
    session_id = Ecto.UUID.generate()

    Repo.insert!(%Session{
      id: session_id,
      source: "client_header",
      started_at: now,
      last_seen_at: now
    })

    agent_id = Ecto.UUID.generate()

    Repo.insert!(%Agent{
      id: agent_id,
      session_id: session_id,
      kind: "main",
      first_seen_at: now,
      last_seen_at: now
    })

    request_id = Ecto.UUID.generate()
    seed_gateway_request(request_id)

    boundary_id = Ecto.UUID.generate()

    Repo.insert!(%Message{
      id: boundary_id,
      agent_id: agent_id,
      identity: :crypto.strong_rand_bytes(32),
      role: "user",
      seq: 0,
      turn_id: boundary_id,
      turn_boundary: true,
      first_request_id: request_id,
      inserted_at: now
    })

    # One block so `ThreadProjector.project/1` has something to project —
    # `perform/1` treats a turn with nothing to project the same as one that
    # does not exist.
    block = %{"type" => "text", "text" => "start the task"}
    encoded = Jason.encode!(block)
    hash = :crypto.strong_rand_bytes(32)

    Repo.insert!(%ContentBlock{
      hash: hash,
      block_hash_version: 1,
      block_type: "text",
      section: "messages",
      role: "user",
      char_len: String.length(encoded),
      byte_len: byte_size(encoded),
      content: encoded,
      content_omitted: false,
      first_seen_at: now
    })

    Repo.insert!(%MessageBlock{message_id: boundary_id, position: 0, block_hash: hash})

    {request_id, boundary_id}
  end

  defp seed_gateway_request(request_id) do
    unique = System.unique_integer([:positive])

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(request_id),
        status: "ok",
        requested_at: DateTime.utc_now(),
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "advisory-#{unique}"),
        chain_id: "advisory-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "advisory-row-#{unique}"),
        inserted_at: DateTime.utc_now()
      }
    ])
  end
end
