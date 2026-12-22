defmodule Mix.Tasks.Ixway.Classifier.ForecastTest do
  @moduledoc """
  What each session in the window comes to (ADR-0091 decision 1).

  `forecast_window/1` is what is driven rather than `run/1`: `run/1` switches
  Oban's queues off and boots the application, which a test cannot usefully
  repeat. The judge is `Client.Stub`, reached the way the task reaches it —
  through the `--as` intent's own strategy options, never hardcoded — which
  is also what lets a test assert that `--dry-run` calls no judge at all.

  The corpus is the point of the outcome vocabulary. On this project's own
  traffic most sessions carrying `ixway/auto` decisions have no readable
  opening ask: the fixture holds one of each kind so a run's summary is a
  statement about the corpus rather than about its successes.

  `async: false`: it injects an intent into the shared registry snapshot and
  swaps `Mix.shell/0`, both node-global.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Intent, Registry}
  alias Ixway.Gateway.Routing.Classifier.{Ask, Client, Document}
  alias Ixway.Observe.{Agent, ContentBlock, Message, MessageBlock, Session}
  alias Ixway.Observe.Routing.Classifier.{ForecastRecord, Forecasts}
  alias Mix.Tasks.Ixway.Classifier.Forecast, as: Task

  @classifier Ixway.Gateway.Routing.Classifier
  @intent "ixway/forecast-eval"

  setup do
    tmp = Path.join(System.tmp_dir!(), "forecast-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    prompt = Path.join(tmp, "prompt.md")
    card = Path.join(tmp, "card.md")
    File.write!(prompt, "forecast p_solve")
    File.write!(card, "the card")
    {:ok, _prompt} = Document.load(prompt)
    {:ok, _card} = Document.load(card)

    Client.Stub.reset()
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    as = "ixway/judge-#{System.unique_integer([:positive])}"
    put_intent(classifier_intent(as, prompt, card))

    on_exit(fn ->
      Mix.shell(shell)
      Client.Stub.reset()
      Document.forget(prompt)
      Document.forget(card)
      File.rm_rf!(tmp)
    end)

    %{
      as: as,
      key: %{
        intent: @intent,
        prompt_revision: Document.revision("forecast p_solve"),
        card_revision: Document.revision("the card"),
        model: "judge-model",
        ask_revision: Ask.ask_revision()
      }
    }
  end

  describe "one session at a time" do
    test "a session with a readable opening ask is forecast and stored", ctx do
      session = seed_session("s-forecast")
      Client.Stub.configure(p_solve: 0.81, notify: self())

      assert [{:forecast, %{p_solve: 0.81}}] = run(ctx)

      assert_receive {:classifier_stub, ask, opts}
      assert ask.opening == "start the task"
      assert opts[:prompt].text == "forecast p_solve"

      assert [row] = Repo.all(ForecastRecord)
      assert row.session_id == session
      assert row.intent == @intent
      assert row.model == "judge-model"
      assert row.card_revision == ctx.key.card_revision
      assert row.ask_revision == Ask.ask_revision()
      assert row.p_solve == 0.81
    end

    test "a session held only under the previous ask revision is forecast again", ctx do
      session = seed_session("s-ask-revision")

      # What the first offline read wrote: a 0.0 forecast made from 4,000
      # characters of harness scaffolding (ADR-0089's correction).
      Forecasts.put(%{ctx.key | ask_revision: "ask@1"}, session, %{p_solve: 0.0})
      Client.Stub.configure(p_solve: 0.81, notify: self())

      assert [{:forecast, %{p_solve: 0.81}}] = run(ctx)
      assert_receive {:classifier_stub, _ask, _opts}

      assert [superseded, current] = Repo.all(from f in ForecastRecord, order_by: f.ask_revision)
      assert {superseded.ask_revision, superseded.p_solve} == {"ask@1", 0.0}
      assert {current.ask_revision, current.p_solve} == {Ask.ask_revision(), 0.81}
    end

    test "the judge's own ledger row is recorded beside the number", ctx do
      seed_session("s-judge")
      judge_request_id = Ecto.UUID.generate()

      Client.Stub.configure(
        result: {:ok, %{p_solve: 0.4, crux: nil, request_id: judge_request_id}}
      )

      assert [{:forecast, %{judge_request_id: ^judge_request_id}}] = run(ctx)
      assert [%{judge_request_id: ^judge_request_id}] = Repo.all(ForecastRecord)
    end

    test "a session already held under the key is skipped without asking", ctx do
      session = seed_session("s-exists")
      Forecasts.put(ctx.key, session, %{p_solve: 0.5})
      Client.Stub.configure(p_solve: 0.81, notify: self())

      assert run(ctx) == [{:skipped, :exists}]
      refute_receive {:classifier_stub, _ask, _opts}, 50
      assert length(Repo.all(ForecastRecord)) == 1
    end

    test "a session that accreted no user turn is skipped as no_turn", ctx do
      seed_session("s-no-turn", accrete: false)
      Client.Stub.configure(p_solve: 0.81, notify: self())

      assert run(ctx) == [{:skipped, :no_turn}]
      refute_receive {:classifier_stub, _ask, _opts}, 50
      assert Repo.all(ForecastRecord) == []
    end

    test "a session whose blocks were never stored is skipped as content_unavailable", ctx do
      seed_session("s-no-content", store_content: false)
      Client.Stub.configure(p_solve: 0.81, notify: self())

      assert run(ctx) == [{:skipped, :content_unavailable}]
      refute_receive {:classifier_stub, _ask, _opts}, 50
      assert Repo.all(ForecastRecord) == []
    end

    test "a judge that fails is reported and writes nothing", ctx do
      seed_session("s-failed")
      Client.Stub.configure(result: {:error, :timeout})

      assert run(ctx) == [{:failed, :timeout}]
      assert Repo.all(ForecastRecord) == []
    end

    test "--dry-run calls no judge and writes nothing", ctx do
      seed_session("s-dry")
      Client.Stub.configure(p_solve: 0.81, notify: self())

      assert run(ctx, dry_run: true) == [{:dry_run, nil}]
      refute_receive {:classifier_stub, _ask, _opts}, 50
      assert Repo.all(ForecastRecord) == []
    end
  end

  describe "the window" do
    test "walks the sessions oldest first and reports every one of them", ctx do
      seed_session("s-old", at: 300)
      seed_session("s-mid", at: 200, store_content: false)
      seed_session("s-new", at: 100, accrete: false)
      Client.Stub.configure(p_solve: 0.6)

      assert [{:forecast, _}, {:skipped, :content_unavailable}, {:skipped, :no_turn}] = run(ctx)
    end

    test "--limit caps sessions, not decisions", ctx do
      seed_session("s-old", at: 300)
      seed_session("s-new", at: 100)
      Client.Stub.configure(p_solve: 0.6)

      assert [{:forecast, _}] = run(ctx, limit: 1)
      assert [%{session_id: "s-old"}] = Repo.all(ForecastRecord)
    end

    test "a session outside the window is not walked", ctx do
      seed_session("s-old", at: 10 * 86_400)
      Client.Stub.configure(p_solve: 0.6)

      assert run(ctx, since: "1d") == []
    end

    test "a decision on some other intent is not this intent's corpus", ctx do
      seed_session("s-other", intent: "ixway/elsewhere")
      Client.Stub.configure(p_solve: 0.6)

      assert run(ctx) == []
    end
  end

  describe "refusals" do
    test "rejects positional and unsupported arguments before application start" do
      assert_raise Mix.Error, ~r/unexpected argument/, fn ->
        Task.parse_args!(["--intent", @intent, "extra"])
      end

      assert_raise Mix.Error, ~r/unsupported option/, fn ->
        Task.parse_args!(["--intent", @intent, "--dry-rnu"])
      end
    end

    test "--as naming no configured intent is refused", ctx do
      assert_raise Mix.Error, ~r/names no configured intent/, fn ->
        Task.forecast_window(intent: @intent, as: "ixway/nowhere", since: "7d")
      end

      _unused = ctx
    end

    test "--as naming an intent running some other strategy is refused" do
      name = "ixway/stage-#{System.unique_integer([:positive])}"

      put_intent(%Intent{
        name: name,
        capability: :standard,
        targets: [%{backend: "econ", model: "model/weak"}],
        strategy: {Ixway.Gateway.Routing.Stage, []},
        mode: :shadow,
        pin: true
      })

      assert_raise Mix.Error, ~r/is configured with/, fn ->
        Task.forecast_window(intent: @intent, as: name, since: "7d")
      end
    end

    test "a missing --intent or --as is refused" do
      assert_raise Mix.Error, ~r/--intent is required/, fn -> Task.forecast_window([]) end

      assert_raise Mix.Error, ~r/--as is required/, fn ->
        Task.forecast_window(intent: @intent)
      end
    end
  end

  describe "instant/1" do
    test "reads a duration relative to now" do
      assert_in_delta DateTime.diff(DateTime.utc_now(), Task.instant("3d")), 3 * 86_400, 5
    end

    test "reads an ISO 8601 instant as itself" do
      assert Task.instant("2026-01-02T03:04:05Z") == ~U[2026-01-02 03:04:05Z]
    end

    test "refuses anything else rather than guessing" do
      assert_raise Mix.Error, ~r/duration or an ISO 8601/, fn -> Task.instant("last tuesday") end
    end
  end

  ## Fixture

  defp run(ctx, extra \\ []) do
    Task.forecast_window(Keyword.merge([intent: @intent, as: ctx.as, since: "7d"], extra))
  end

  defp classifier_intent(name, prompt, card) do
    %Intent{
      name: name,
      capability: :standard,
      targets: [
        %{backend: "econ", model: "model/weak"},
        %{backend: "prem", model: "model/strong"}
      ],
      strategy:
        {@classifier,
         [
           model: "judge-model",
           prompt_file: prompt,
           card_file: card,
           client: Client.Stub,
           call: :deferred
         ]},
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

  # One client-asserted session: a derived session, an agent, one settled
  # request carrying a decision on the intent under evaluation, and — unless
  # the case is about their absence — two accreted user messages.
  defp seed_session(session_key, opts \\ []) do
    now = DateTime.utc_now()
    derived = Ecto.UUID.generate()

    Repo.insert!(%Session{
      id: derived,
      source: "client_header",
      started_at: now,
      last_seen_at: now
    })

    request_id = Ecto.UUID.generate()

    seed_request(request_id, session_key, derived,
      at: Keyword.get(opts, :at, 100),
      intent: Keyword.get(opts, :intent, @intent)
    )

    if Keyword.get(opts, :accrete, true) do
      agent_id = Ecto.UUID.generate()

      Repo.insert!(%Agent{
        id: agent_id,
        session_id: derived,
        kind: "main",
        first_seen_at: now,
        last_seen_at: now
      })

      turn_id = Ecto.UUID.generate()
      opening = turn_id
      follow_up = Ecto.UUID.generate()

      seed_message(opening, agent_id, 0, turn_id, request_id, now)
      seed_message(follow_up, agent_id, 2, turn_id, request_id, now)

      if Keyword.get(opts, :store_content, true) do
        seed_block(opening, "start the task", now)
        seed_block(follow_up, "and then finish it", now)
      end
    end

    session_key
  end

  defp seed_request(request_id, session_key, derived, opts) do
    unique = System.unique_integer([:positive])

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(request_id),
        session_id: session_key,
        session_source: "client_header",
        derived_session_id: Ecto.UUID.dump!(derived),
        status: "ok",
        requested_at: DateTime.add(DateTime.utc_now(), -Keyword.fetch!(opts, :at), :second),
        routing_decision: %{
          "intent" => Keyword.fetch!(opts, :intent),
          "decision_id" => Ecto.UUID.generate()
        },
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "forecast-#{unique}"),
        chain_id: "forecast-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "forecast-row-#{unique}"),
        inserted_at: DateTime.utc_now()
      }
    ])
  end

  defp seed_message(id, agent_id, seq, turn_id, request_id, now) do
    Repo.insert!(%Message{
      id: id,
      agent_id: agent_id,
      identity: :crypto.strong_rand_bytes(32),
      role: "user",
      seq: seq,
      turn_id: turn_id,
      turn_boundary: seq == 0,
      first_request_id: request_id,
      inserted_at: now
    })
  end

  defp seed_block(message_id, text, now) do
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

    Repo.insert!(%MessageBlock{message_id: message_id, position: 0, block_hash: hash})
  end
end
