defmodule Ixway.Observe.Routing.Classifier.AdvisoryTest do
  @moduledoc """
  The deferred path end to end: the accretion-time enqueue, the projection of
  an accreted thread, the judge call, and the cache write `rank/3` then reads.

  Intents naming the classifier are built as `%Ixway.Gateway.Intent{}` structs
  and injected into the live `Ixway.Gateway.Registry` snapshot rather than
  going through `Intent.from_config!/1` — which is why this module is not
  async: it mutates the node's one published topology, the same reason
  `Ixway.Observe.Routing.External.AdvisoryTest` beside it gives.

  The cache is the real one — a node-local ETS table with no database
  underneath it, so there is nothing a stub would isolate. The judge is
  `Client.Stub`, reached the way `Advisory` expects: through the injected
  intent's own strategy opts, never hardcoded.
  """

  use Ixway.DataCase, async: false

  alias Ixway.ClassifierAskFixture, as: Fixture
  alias Ixway.Gateway.{Intent, Registry}
  alias Ixway.Gateway.Routing.Classifier
  alias Ixway.Gateway.Routing.Classifier.{Ask, Cache, Client, Document}
  alias Ixway.Observe.{Agent, ContentBlock, Message, MessageBlock, Session}
  alias Ixway.Observe.Routing.Classifier.{Advisory, AskProjector}
  alias Ixway.Observe.Routing.Handoff

  @classifier Ixway.Gateway.Routing.Classifier
  @external Ixway.Gateway.Routing.External

  setup do
    tmp = Path.join(System.tmp_dir!(), "advisory-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    prompt = Path.join(tmp, "prompt.md")
    card = Path.join(tmp, "card.md")
    File.write!(prompt, "forecast p_solve")
    File.write!(card, "the card")
    {:ok, _} = Document.load(prompt)
    {:ok, _} = Document.load(card)

    Cache.reset()
    Client.Stub.reset()

    on_exit(fn ->
      Cache.reset()
      Client.Stub.reset()
      Document.forget(prompt)
      Document.forget(card)
      File.rm_rf!(tmp)
    end)

    %{prompt: prompt, card: card}
  end

  describe "maybe_schedule/1" do
    test "enqueues for a request resolved through a deferred-classifier intent", files do
      intent_name = unique_intent_name()
      put_intent(classifier_intent(intent_name, files, call: :deferred))

      # Deliberately distinct: the job must be keyed by `session_id` — the
      # client-asserted key `rank/3` reads at lookup time — never by
      # `derived_session_id`, which no strategy ever sees. ADR-0082's own
      # evidence section records what keying it the other way costs.
      session_id = Ecto.UUID.generate()
      {request_id, turn_id} = seed_touched_turn()

      assert Advisory.maybe_schedule(request(request_id, session_id, intent_name)) == 1

      assert_enqueued(
        worker: Advisory,
        args: %{"session_id" => session_id, "intent" => intent_name, "turn_id" => turn_id}
      )
    end

    test "does not enqueue for a blocking-classifier intent", files do
      intent_name = unique_intent_name()
      put_intent(classifier_intent(intent_name, files, call: :blocking))
      {request_id, _turn_id} = seed_touched_turn()

      assert Advisory.maybe_schedule(request(request_id, Ecto.UUID.generate(), intent_name)) == 0
      refute_enqueued(worker: Advisory)
    end

    test "does not enqueue for an :off classifier intent", files do
      intent_name = unique_intent_name()
      put_intent(classifier_intent(intent_name, files, call: :off))
      {request_id, _turn_id} = seed_touched_turn()

      assert Advisory.maybe_schedule(request(request_id, Ecto.UUID.generate(), intent_name)) == 0
      refute_enqueued(worker: Advisory)
    end

    test "does not enqueue for an intent running some other strategy" do
      intent_name = unique_intent_name()
      put_intent(external_intent(intent_name))
      {request_id, _turn_id} = seed_touched_turn()

      assert Advisory.maybe_schedule(request(request_id, Ecto.UUID.generate(), intent_name)) == 0
      refute_enqueued(worker: Advisory)
    end

    test "does not enqueue for an intent with the default strategy" do
      intent_name = unique_intent_name()

      put_intent(
        Intent.from_config!(%{
          name: intent_name,
          capability: :standard,
          targets: [%{backend: "econ", model: "model/weak"}]
        })
      )

      {request_id, _turn_id} = seed_touched_turn()

      assert Advisory.maybe_schedule(request(request_id, Ecto.UUID.generate(), intent_name)) == 0
      refute_enqueued(worker: Advisory)
    end

    test "does not enqueue when the request touched no new content", files do
      intent_name = unique_intent_name()
      put_intent(classifier_intent(intent_name, files, call: :deferred))

      # A request id nothing accreted under: no `Message` names it as
      # `first_request_id`, so there is nothing fresher to forecast from.
      orphan = Ecto.UUID.generate()

      assert Advisory.maybe_schedule(request(orphan, Ecto.UUID.generate(), intent_name)) == 0
      refute_enqueued(worker: Advisory)
    end

    test "does not enqueue for a generated session", files do
      intent_name = unique_intent_name()
      put_intent(classifier_intent(intent_name, files, call: :deferred))
      {request_id, _turn_id} = seed_touched_turn()

      assert Advisory.maybe_schedule(
               request(request_id, Ecto.UUID.generate(), intent_name, "generated")
             ) == 0

      refute_enqueued(worker: Advisory)
    end

    test "fails loudly when accretion omits session_source", files do
      intent_name = unique_intent_name()
      put_intent(classifier_intent(intent_name, files, call: :deferred))
      {request_id, _turn_id} = seed_touched_turn()

      request =
        request(request_id, Ecto.UUID.generate(), intent_name) |> Map.delete(:session_source)

      assert_raise KeyError, fn -> Advisory.maybe_schedule(request) end
      refute_enqueued(worker: Advisory)
    end
  end

  describe "perform/1" do
    test "projects the thread, asks the judge, and writes the cache rank/3 reads", files do
      intent_name = unique_intent_name()
      put_intent(classifier_intent(intent_name, files, call: :deferred))

      session_id = Ecto.UUID.generate()
      {_request_id, turn_id} = seed_touched_turn()
      Client.Stub.configure(p_solve: 0.83, notify: self())

      assert Advisory.perform(job(session_id, intent_name, turn_id)) == :ok

      assert_receive {:classifier_stub, ask, opts}
      assert ask.opening == "start the task"
      assert ask.latest == "and then finish it"
      assert opts[:prompt].text == "forecast p_solve"
      assert opts[:timeout_ms] == 10_000

      assert {:ok, {:ok, 0.83}, _at, :deferred} = Cache.lookup(session_id, intent_name)
    end

    test "rank/3 then reads that verdict off the request path", files do
      intent_name = unique_intent_name()
      intent = put_intent(classifier_intent(intent_name, files, call: :deferred))

      session_id = Ecto.UUID.generate()
      {_request_id, turn_id} = seed_touched_turn()
      Client.Stub.configure(p_solve: 0.83)

      assert Advisory.perform(job(session_id, intent_name, turn_id)) == :ok

      {@classifier, opts} = intent.strategy

      context = %{
        requested_model: intent_name,
        intent: %{name: intent_name},
        constraints: %{},
        dialect: :anthropic,
        session_id: session_id,
        key_role: nil,
        request: %{},
        parsed_body: nil,
        candidate_states: [
          %{"backend" => "econ", "model" => "model/weak", "capability_class" => "standard"},
          %{"backend" => "prem", "model" => "model/strong", "capability_class" => "frontier"}
        ],
        prices: fn -> %{} end
      }

      candidates = [
        %{backend: "prem", model: "model/strong"},
        %{backend: "econ", model: "model/weak"}
      ]

      assert {:ranked, [%{backend: "econ"} | _rest], replay} =
               Classifier.rank(context, candidates, opts)

      assert replay.feature_values.p_solve == 0.83
      assert replay.decision_source == :cached_forecast
    end

    test "one forecast per session: a second job does not re-ask", files do
      intent_name = unique_intent_name()
      put_intent(classifier_intent(intent_name, files, call: :deferred))

      session_id = Ecto.UUID.generate()
      {_request_id, turn_id} = seed_touched_turn()
      Client.Stub.configure(p_solve: 0.83, notify: self())

      assert Advisory.perform(job(session_id, intent_name, turn_id)) == :ok
      assert_receive {:classifier_stub, _ask, _opts}

      assert Advisory.perform(job(session_id, intent_name, turn_id)) == :ok
      refute_receive {:classifier_stub, _ask, _opts}, 50
    end

    test "a failed forecast is cached and reported, so Oban retries it", files do
      intent_name = unique_intent_name()
      put_intent(classifier_intent(intent_name, files, call: :deferred))

      session_id = Ecto.UUID.generate()
      {_request_id, turn_id} = seed_touched_turn()
      Client.Stub.configure(result: {:error, :timeout}, notify: self())

      assert Advisory.perform(job(session_id, intent_name, turn_id)) == {:error, :timeout}
      assert {:ok, {:error, :timeout}, _at, :deferred} = Cache.lookup(session_id, intent_name)

      # A failure is not a forecast, so the next settled turn asks again.
      assert_receive {:classifier_stub, _ask, _opts}
      Advisory.perform(job(session_id, intent_name, turn_id))
      assert_receive {:classifier_stub, _ask, _opts}
    end

    test "a turn with nothing to project succeeds without asking", files do
      intent_name = unique_intent_name()
      put_intent(classifier_intent(intent_name, files, call: :deferred))
      Client.Stub.configure(p_solve: 0.83, notify: self())

      session_id = Ecto.UUID.generate()

      assert Advisory.perform(job(session_id, intent_name, Ecto.UUID.generate())) == :ok
      assert :none = Cache.lookup(session_id, intent_name)
      refute_receive {:classifier_stub, _ask, _opts}, 50
    end

    test "a thread whose text was never stored is judged from the bytes settlement held",
         files do
      intent_name = unique_intent_name()
      put_intent(classifier_intent(intent_name, files, call: :deferred))
      session_id = Ecto.UUID.generate()
      {request_id, turn_id} = seed_touched_turn(store_content: false)
      assert {:error, :content_unavailable} = AskProjector.project(turn_id)

      {:ok, held} =
        Ask.from_body(%{
          "messages" => [
            %{"role" => "user", "content" => "start the task"},
            %{"role" => "user", "content" => "and then finish it"}
          ]
        })

      assert :ok = Handoff.put(%{ask: {:ok, held}}, request_id)
      on_exit(&Handoff.reset/0)
      Client.Stub.configure(p_solve: 0.83, notify: self())

      assert Advisory.perform(job(session_id, intent_name, turn_id, request_id)) == :ok
      assert_receive {:classifier_stub, ask, _opts}
      assert ask == held
      assert {:ok, {:ok, 0.83}, _at, :deferred} = Cache.lookup(session_id, intent_name)
    end

    test "an intent that stopped being a classifier does nothing" do
      intent_name = unique_intent_name()
      put_intent(external_intent(intent_name))
      {_request_id, turn_id} = seed_touched_turn()
      session_id = Ecto.UUID.generate()

      assert Advisory.perform(job(session_id, intent_name, turn_id)) == :ok
      assert :none = Cache.lookup(session_id, intent_name)
    end
  end

  describe "AskProjector.project/1" do
    test "takes the thread's first and last user messages and redacts them" do
      {_request_id, turn_id} = seed_touched_turn(latest: "email ada@example.com the diff")

      assert {:ok, ask} = AskProjector.project(turn_id)
      assert ask.opening == "start the task"
      refute ask.latest =~ "ada@example.com"
      assert ask.latest =~ "[PII:"
    end

    test "a turn that does not exist is not found" do
      assert {:error, :not_found} = AskProjector.project(Ecto.UUID.generate())
    end

    test "a thread with no user message is not found" do
      {_request_id, turn_id} = seed_touched_turn(role: "assistant")

      assert {:error, :not_found} = AskProjector.project(turn_id)
    end

    test "a thread whose blocks were never stored is content-unavailable" do
      {_request_id, turn_id} = seed_touched_turn(store_content: false)

      assert {:error, :content_unavailable} = AskProjector.project(turn_id)
    end
  end

  describe "AskProjector.project/2" do
    test "`until_seq` keeps a later turn's user message out of the follow-up" do
      {request_id, turn_id} = seed_touched_turn()
      agent_id = agent_of(turn_id)
      now = DateTime.utc_now()

      # Its own turn: `messages.turn_id` names the boundary message's id, so a
      # later turn opens with the message that starts it.
      later = Ecto.UUID.generate()
      seed_message(later, agent_id, "user", 4, later, request_id, now)
      seed_block(later, "actually, do something else entirely", 0, now)

      # Unbounded — what the deferred worker asks for, and what ADR-0091 says
      # an offline forecast must not be handed: the session's last word.
      assert {:ok, whole} = AskProjector.project(turn_id)
      assert whole.latest =~ "something else entirely"

      # Bounded to the opening turn: what a blocking judge would have seen on
      # the session's first request.
      assert {:ok, bounded} = AskProjector.project(turn_id, until_seq: 2)
      assert bounded.opening == "start the task"
      assert bounded.latest == "and then finish it"
    end

    test "the bound never cuts the opening out from under the projection" do
      {_request_id, turn_id} = seed_touched_turn()

      assert {:ok, ask} = AskProjector.project(turn_id, until_seq: 0)
      assert ask.opening == "start the task"
      assert ask.latest == "start the task"
    end
  end

  describe "AskProjector and harness scaffolding (ADR-0089, corrected)" do
    test "a scaffolding-only first message is skipped and the next one opens" do
      {_request_id, turn_id} = seed_touched_turn(opening: Fixture.reminder_only())

      assert {:ok, ask} = AskProjector.project(turn_id)
      assert ask.opening == "and then finish it"
      assert ask.latest == "and then finish it"
    end

    test "the follow-up skips a trailing scaffolding-only message" do
      {_request_id, turn_id} = seed_touched_turn(latest: Fixture.reminder_only())

      assert {:ok, ask} = AskProjector.project(turn_id)
      assert ask.opening == "start the task"
      assert ask.latest == "start the task"
    end

    test "`until_seq` still bounds the follow-up after a skip" do
      {request_id, turn_id} = seed_touched_turn(opening: Fixture.reminder_only())
      agent_id = agent_of(turn_id)
      now = DateTime.utc_now()

      later = Ecto.UUID.generate()
      seed_message(later, agent_id, "user", 4, later, request_id, now)
      seed_block(later, "actually, do something else entirely", 0, now)

      assert {:ok, bounded} = AskProjector.project(turn_id, until_seq: 2)
      assert bounded.opening == "and then finish it"
      assert bounded.latest == "and then finish it"

      # Unbounded, the later turn is the follow-up — so the bound above is
      # what kept it out, not the skip.
      assert {:ok, whole} = AskProjector.project(turn_id)
      assert whole.latest =~ "something else entirely"
    end

    test "a thread whose every user message is scaffolding has no readable ask" do
      {_request_id, turn_id} =
        seed_touched_turn(opening: Fixture.reminder_only(), latest: Fixture.reminder_only())

      assert {:error, :content_unavailable} = AskProjector.project(turn_id)
    end

    test "the measured Claude Code opening projects to the 72-character ask" do
      {_request_id, turn_id} = seed_touched_turn(opening: Fixture.opening_message())

      assert {:ok, ask} = AskProjector.project(turn_id, until_seq: 0)
      assert ask.opening == Fixture.ask()
    end

    test "stored slash-command wrappers project exactly like the live body" do
      command = Fixture.command("/review", "Review the current branch.", "focus on routing")
      {_request_id, turn_id} = seed_touched_turn(opening: command)

      assert {:ok, stored} = AskProjector.project(turn_id, until_seq: 0)

      assert {:ok, live} =
               Ask.from_body(%{"messages" => [%{"role" => "user", "content" => command}]})

      assert stored == live
      assert stored.opening == "/review focus on routing"
    end

    test "a stored model command is skipped as control-only" do
      model = Fixture.command("/model", "Set model", "opus")
      {_request_id, turn_id} = seed_touched_turn(opening: model)

      assert {:ok, ask} = AskProjector.project(turn_id)
      assert ask.opening == "and then finish it"
      assert ask.latest == "and then finish it"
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

  defp request(request_id, session_id, intent_name, session_source \\ "client_header") do
    %{
      id: request_id,
      session_id: session_id,
      session_source: session_source,
      derived_session_id: Ecto.UUID.generate(),
      routing_decision: %{"intent" => intent_name}
    }
  end

  defp unique_intent_name, do: "ixway/classifier-test-#{System.unique_integer([:positive])}"

  defp classifier_intent(name, files, extra) do
    opts =
      Keyword.merge(
        [
          model: "judge-model",
          prompt_file: files.prompt,
          card_file: files.card,
          client: Client.Stub
        ],
        extra
      )

    %Intent{
      name: name,
      capability: :standard,
      targets: [
        %{backend: "econ", model: "model/weak"},
        %{backend: "prem", model: "model/strong"}
      ],
      strategy: {@classifier, opts},
      mode: :shadow,
      pin: true
    }
  end

  defp external_intent(name) do
    %Intent{
      name: name,
      capability: :standard,
      targets: [%{backend: "econ", model: "model/weak"}],
      strategy: {@external, [route_id: "r", call: :advisory]},
      mode: :shadow,
      pin: true
    }
  end

  defp put_intent(intent) do
    snapshot = Registry.snapshot()
    :ok = Registry.put_intent(intent)
    on_exit(fn -> Registry.restore(snapshot) end)
    intent
  end

  # A thread with two user messages — the projector reads the first and the
  # last, and a fixture with one of each could not tell them apart.
  defp seed_touched_turn(opts \\ []) do
    role = Keyword.get(opts, :role, "user")
    opening = Keyword.get(opts, :opening, "start the task")
    latest = Keyword.get(opts, :latest, "and then finish it")
    store_content? = Keyword.get(opts, :store_content, true)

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
    seed_message(boundary_id, agent_id, role, 0, boundary_id, request_id, now)
    seed_message(Ecto.UUID.generate(), agent_id, role, 2, boundary_id, request_id, now)

    if store_content? do
      [{boundary_id, opening, 0}]
      |> Kernel.++([{last_message(agent_id, 2), latest, 0}])
      |> Enum.each(fn {message_id, text, position} ->
        seed_block(message_id, text, position, now)
      end)
    end

    {request_id, boundary_id}
  end

  defp agent_of(turn_id) do
    Repo.one!(from m in Message, where: m.turn_id == ^turn_id, limit: 1, select: m.agent_id)
  end

  defp last_message(agent_id, seq) do
    Repo.one!(from m in Message, where: m.agent_id == ^agent_id and m.seq == ^seq, select: m.id)
  end

  defp seed_message(id, agent_id, role, seq, turn_id, request_id, now) do
    Repo.insert!(%Message{
      id: id,
      agent_id: agent_id,
      identity: :crypto.strong_rand_bytes(32),
      role: role,
      seq: seq,
      turn_id: turn_id,
      turn_boundary: seq == 0,
      first_request_id: request_id,
      inserted_at: now
    })
  end

  defp seed_block(message_id, text, position, now) do
    encoded = Jason.encode!(%{"type" => "text", "text" => text})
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

    Repo.insert!(%MessageBlock{message_id: message_id, position: position, block_hash: hash})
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
        idempotency_key: :crypto.hash(:sha256, "classifier-#{unique}"),
        chain_id: "classifier-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "classifier-row-#{unique}"),
        inserted_at: DateTime.utc_now()
      }
    ])
  end
end
