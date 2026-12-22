defmodule Ixway.Gateway.Routing.ClassifierTest do
  use ExUnit.Case, async: false

  alias Ixway.ClassifierAskFixture, as: Fixture
  alias Ixway.Gateway.Routing.Classifier
  alias Ixway.Gateway.Routing.Classifier.{Ask, Cache, Client, Document}

  @efficient %{backend: "ollama", model: "qwen3-coder:30b"}
  @capable %{backend: "cloud", model: "claude-opus-5"}
  @unclassed %{backend: "cloud", model: "some-other"}

  @candidates [@efficient, @capable]

  @states [
    %{"backend" => "ollama", "model" => "qwen3-coder:30b", "capability_class" => "standard"},
    %{"backend" => "cloud", "model" => "claude-opus-5", "capability_class" => "frontier"},
    %{"backend" => "cloud", "model" => "some-other", "capability_class" => "light"}
  ]

  @intent "ixway/classified"

  setup context do
    tmp = Path.join(System.tmp_dir!(), "classifier-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    prompt = Path.join(tmp, "prompt.md")
    card = Path.join(tmp, "card.md")
    File.write!(prompt, "forecast p_solve")
    File.write!(card, "the efficient model can do X")

    Cache.reset()
    Client.Stub.reset()
    System.delete_env("IXWAY_ROUTING_CLASSIFIER_ON_PATH")
    System.delete_env("IXWAY_ROUTING_CLASSIFIER_THRESHOLD")

    if context[:on_path] == false, do: System.put_env("IXWAY_ROUTING_CLASSIFIER_ON_PATH", "false")

    on_exit(fn ->
      Cache.reset()
      Client.Stub.reset()
      Document.forget(prompt)
      Document.forget(card)
      File.rm_rf!(tmp)
      System.delete_env("IXWAY_ROUTING_CLASSIFIER_ON_PATH")
      System.delete_env("IXWAY_ROUTING_CLASSIFIER_THRESHOLD")
    end)

    %{prompt: prompt, card: card, tmp: tmp}
  end

  defp opts(%{prompt: prompt, card: card}, extra \\ []) do
    Keyword.merge(
      [
        model: "judge-model",
        prompt_file: prompt,
        card_file: card,
        client: Client.Stub
      ],
      extra
    )
  end

  # `validate_opts/1` is what loads the documents, exactly as intent load
  # does. A rank test that skipped it would be ranking against a memo no
  # deployment could have.
  defp loaded(files, extra \\ []) do
    declared = opts(files, extra)
    :ok = Classifier.validate_opts(declared)
    declared
  end

  defp context(overrides \\ []) do
    Map.merge(
      %{
        requested_model: "ixway/classified",
        intent: %{name: @intent},
        constraints: %{},
        dialect: :anthropic,
        session_id: "sess-#{System.unique_integer([:positive])}",
        key_role: nil,
        request: %{},
        parsed_body: %{
          "model" => "ixway/classified",
          "messages" => [
            %{"role" => "user", "content" => "make the button blue"},
            %{"role" => "assistant", "content" => "ok"},
            %{"role" => "user", "content" => "now make it green"}
          ]
        },
        candidate_states: @states,
        prices: fn -> %{} end
      },
      Map.new(overrides)
    )
  end

  describe "validate_opts/1" do
    test "accepts the minimal opts", files do
      assert :ok = Classifier.validate_opts(opts(files))
    end

    test "requires a model", files do
      assert {:error, message} = Classifier.validate_opts(Keyword.delete(opts(files), :model))
      assert message =~ "model is required"
    end

    test "requires a prompt_file", files do
      assert {:error, message} =
               Classifier.validate_opts(Keyword.delete(opts(files), :prompt_file))

      assert message =~ "prompt_file"
    end

    test "requires a card_file", files do
      assert {:error, message} = Classifier.validate_opts(Keyword.delete(opts(files), :card_file))
      assert message =~ "card_file"
    end

    test "refuses an unreadable file", files do
      missing = Path.join(files.tmp, "nope.md")

      assert {:error, message} = Classifier.validate_opts(opts(files, card_file: missing))
      assert message =~ "card_file"
      assert message =~ "cannot read"
    end

    test "refuses an empty file", files do
      File.write!(files.card, "")
      assert {:error, message} = Classifier.validate_opts(opts(files))
      assert message =~ "is empty"
    end

    test "rejects an unknown call mode", files do
      assert {:error, message} = Classifier.validate_opts(opts(files, call: :sometimes))
      assert message =~ "call must be one of"
    end

    test "accepts each call mode the strategy implements", files do
      assert :ok = Classifier.validate_opts(opts(files, call: :deferred))
      assert :ok = Classifier.validate_opts(opts(files, call: :off))
    end

    test "rejects a threshold outside the unit interval", files do
      assert {:error, message} = Classifier.validate_opts(opts(files, threshold: 1.5))
      assert message =~ "0.0..1.0"
    end

    test "rejects capable and efficient naming the same class", files do
      assert {:error, message} =
               Classifier.validate_opts(opts(files, capable: :standard, efficient: :standard))

      assert message =~ "must name different classes"
    end

    test "rejects a client that is not one", files do
      assert {:error, message} = Classifier.validate_opts(opts(files, client: Enum))
      assert message =~ "does not implement"
    end

    test "rejects an invalid explicit loopback URL while loading the intent", files do
      previous = Application.get_env(:ixway, Classifier)
      Application.put_env(:ixway, Classifier, gateway_url: "https://ixway.example")

      on_exit(fn ->
        if previous do
          Application.put_env(:ixway, Classifier, previous)
        else
          Application.delete_env(:ixway, Classifier)
        end
      end)

      assert {:error, message} =
               files
               |> opts()
               |> Keyword.delete(:client)
               |> Classifier.validate_opts()

      assert message =~ "gateway_url must use a loopback host"
    end

    test "rejects an unknown option", files do
      assert {:error, message} = Classifier.validate_opts(opts(files, bogus: 1))
      assert message =~ "bogus"
    end
  end

  describe "the verdict" do
    test "p_solve at or above the threshold heads the efficient tier", files do
      declared = loaded(files, threshold: 0.5)
      Cache.put(session(), @intent, {:ok, 0.9}, :deferred)

      assert {:ranked, [@efficient, @capable], replay} =
               Classifier.rank(context(session_id: session()), @candidates, declared)

      assert replay.verdict == :efficient
      assert replay.feature_values.p_solve == 0.9
      assert replay.feature_values.threshold == 0.5
      assert replay.decision_source == :cached_forecast
      assert replay.fallback == nil
    end

    test "p_solve below the threshold heads the capable tier", files do
      declared = loaded(files, threshold: 0.5)
      Cache.put(session(), @intent, {:ok, 0.1}, :deferred)

      assert {:ranked, [@capable, @efficient], replay} =
               Classifier.rank(context(session_id: session()), @candidates, declared)

      assert replay.verdict == :capable
    end

    test "an unclassed candidate ranks last whichever tier wins", files do
      declared = loaded(files)
      Cache.put(session(), @intent, {:ok, 0.9}, :deferred)

      assert {:ranked, [@efficient, @capable, @unclassed], replay} =
               Classifier.rank(
                 context(session_id: session()),
                 [@efficient, @capable, @unclassed],
                 declared
               )

      assert replay.feature_values.unclassed_candidates == 1
    end

    test "the settings override beats the intent's own threshold", files do
      declared = loaded(files, threshold: 0.95)
      Cache.put(session(), @intent, {:ok, 0.6}, :deferred)

      # Under the intent's 0.95 this is capable. Under the operator's 0.5 it
      # is efficient, and the operator's value is what a live tunable means.
      System.put_env("IXWAY_ROUTING_CLASSIFIER_THRESHOLD", "0.5")

      assert {:ranked, [@efficient | _rest], replay} =
               Classifier.rank(context(session_id: session()), @candidates, declared)

      assert replay.feature_values.threshold == 0.5
    end

    test "records the judge, the mode and both document revisions", files do
      declared = loaded(files)
      Cache.put(session(), @intent, {:ok, 0.9}, :deferred)

      assert {:ranked, _ranked, replay} =
               Classifier.rank(context(session_id: session()), @candidates, declared)

      assert replay.feature_values.model == "judge-model"
      assert replay.feature_values.call == :deferred
      assert replay.feature_values.prompt_revision == Document.revision("forecast p_solve")

      assert replay.feature_values.card_revision ==
               Document.revision("the efficient model can do X")
    end

    test "a candidate list missing the chosen tier falls back with the reason", files do
      declared = loaded(files)
      Cache.put(session(), @intent, {:ok, 0.9}, :deferred)

      # The efficient tier won and is not on offer.
      assert {:ranked, [@capable], replay} =
               Classifier.rank(context(session_id: session()), [@capable], declared)

      assert replay.fallback == {:tier_not_in_candidates, :efficient}
      assert replay.verdict == nil
    end
  end

  describe "call: :off" do
    test "declines outright so the router records it", files do
      declared = loaded(files, call: :off)
      Cache.put(session(), @intent, {:ok, 0.9}, :deferred)

      assert :fallback = Classifier.rank(context(session_id: session()), @candidates, declared)
    end
  end

  describe "the role-key guard" do
    for role <- ~w(routing extraction classification ask) do
      test "a #{role}-role request is never classified", files do
        declared = loaded(files)
        Cache.put(session(), @intent, {:ok, 0.9}, :deferred)

        assert {:ranked, @candidates, replay} =
                 Classifier.rank(
                   context(session_id: session(), key_role: unquote(role)),
                   @candidates,
                   declared
                 )

        assert replay.fallback == {:ixway_role_key, unquote(role)}
        assert replay.verdict == nil
      end
    end

    @tag :on_path
    test "and a role key never reaches the judge, even blocking", files do
      declared = loaded(files, call: :blocking)
      Client.Stub.configure(p_solve: 0.9, notify: self())

      assert {:ranked, @candidates, replay} =
               Classifier.rank(
                 context(session_id: session(), key_role: "routing"),
                 @candidates,
                 declared
               )

      assert replay.fallback == {:ixway_role_key, "routing"}
      refute_receive {:classifier_stub, _ask, _opts}, 50
    end
  end

  describe "privacy mode" do
    test "a private key's request reads no cached verdict", files do
      declared = loaded(files)
      Cache.put(session(), @intent, {:ok, 0.9}, :deferred)

      assert {:ranked, @candidates, replay} =
               Classifier.rank(
                 context(session_id: session(), task_signals: %{private: true}),
                 @candidates,
                 declared
               )

      assert replay.fallback == :privacy_mode
      assert replay.verdict == nil
    end

    @tag :on_path
    test "a private key's first request never reaches the judge, even blocking", files do
      declared = loaded(files, call: :blocking)
      Client.Stub.configure(p_solve: 0.9, notify: self())

      assert {:ranked, @candidates, replay} =
               Classifier.rank(
                 context(session_id: session(), task_signals: %{private: true}),
                 @candidates,
                 declared
               )

      assert replay.fallback == :privacy_mode
      refute_receive {:classifier_stub, _ask, _opts}, 50
      assert Cache.lookup(session(), @intent) == :none
    end

    @tag :on_path
    test "a key that is not private still reaches the judge", files do
      declared = loaded(files, call: :blocking)
      Client.Stub.configure(p_solve: 0.9, notify: self())

      Classifier.rank(
        context(session_id: session(), task_signals: %{private: false}),
        @candidates,
        declared
      )

      assert_receive {:classifier_stub, _ask, _opts}
    end
  end

  describe "call: :deferred" do
    test "a cold cache falls back with the reason", files do
      declared = loaded(files)

      assert {:ranked, @candidates, replay} =
               Classifier.rank(context(session_id: session()), @candidates, declared)

      assert replay.fallback == :no_cached_verdict
    end

    test "never calls the judge itself", files do
      declared = loaded(files)
      Client.Stub.configure(p_solve: 0.9, notify: self())

      Classifier.rank(context(session_id: session()), @candidates, declared)

      refute_receive {:classifier_stub, _ask, _opts}, 50
    end

    test "a cached failure falls back without re-asking", files do
      declared = loaded(files)
      Cache.put(session(), @intent, {:error, :timeout}, :deferred)
      Client.Stub.configure(p_solve: 0.9, notify: self())

      assert {:ranked, @candidates, replay} =
               Classifier.rank(context(session_id: session()), @candidates, declared)

      assert replay.fallback == {:cached_error, :timeout}
      refute_receive {:classifier_stub, _ask, _opts}, 50
    end

    test "a request with no session id falls back", files do
      declared = loaded(files)

      assert {:ranked, @candidates, replay} =
               Classifier.rank(context(session_id: nil), @candidates, declared)

      assert replay.fallback == :no_session_id
    end

    test "the projection's revision is recorded on a ranked and a fallen-back decision", files do
      declared = loaded(files)
      session = session()

      assert {:ranked, @candidates, fell_back} =
               Classifier.rank(context(session_id: session), @candidates, declared)

      assert fell_back.feature_values.ask_revision == Ask.ask_revision()

      Cache.put(session, @intent, {:ok, 0.9}, :deferred)

      assert {:ranked, [@efficient | _rest], ranked} =
               Classifier.rank(context(session_id: session), @candidates, declared)

      assert ranked.feature_values.ask_revision == Ask.ask_revision()
    end
  end

  describe "call: :blocking" do
    @tag on_path: false
    test "is refused at intent load while consent is false", files do
      assert {:error, message} = Classifier.validate_opts(opts(files, call: :blocking))
      assert message =~ "routing.classifier.on_path"
      assert message =~ "blocking"
    end

    @tag :on_path
    test "is accepted at intent load once consent is given", files do
      assert :ok = Classifier.validate_opts(opts(files, call: :blocking))
    end

    @tag :on_path
    test "the first request calls the judge and writes the cache", files do
      declared = loaded(files, call: :blocking)
      Client.Stub.configure(p_solve: 0.9, crux: "one-line change", notify: self())

      assert {:ranked, [@efficient | _rest], replay} =
               Classifier.rank(context(session_id: session()), @candidates, declared)

      assert replay.decision_source == :blocking_forecast
      assert replay.feature_values.crux == "one-line change"
      assert_receive {:classifier_stub, ask, judge_opts}
      assert ask.opening == "make the button blue"
      assert ask.latest == "now make it green"
      assert judge_opts[:prompt].text == "forecast p_solve"
      assert judge_opts[:card].text == "the efficient model can do X"
      assert judge_opts[:timeout_ms] == 2_000

      assert {:ok, {:ok, 0.9}, _at, :blocking} = Cache.lookup(session(), @intent)
    end

    @tag :on_path
    test "the judge is handed the ask, not the harness's scaffolding", files do
      declared = loaded(files, call: :blocking)
      Client.Stub.configure(p_solve: 0.9, notify: self())

      # The measured shape: an opening message that is 38,315 characters of
      # `<system-reminder>` around a 72-character ask, and a follow-up a
      # harness sent on the user's behalf. Before ADR-0089's correction the
      # judge read the first 4,000 characters of the reminders and forecast
      # 0.0, reasoning that no task had been asked for yet.
      body = %{
        "model" => "ixway/classified",
        "messages" => [
          %{"role" => "user", "content" => Fixture.opening_message()},
          %{"role" => "assistant", "content" => "reading the logs"},
          %{"role" => "user", "content" => "Tool loaded."}
        ]
      }

      assert {:ranked, _order, _replay} =
               Classifier.rank(
                 context(session_id: session(), parsed_body: body),
                 @candidates,
                 declared
               )

      assert_receive {:classifier_stub, ask, _judge_opts}
      assert ask.opening == Fixture.ask()
      assert String.length(ask.opening) == 72
      assert ask.latest == "Tool loaded."
    end

    @tag :on_path
    test "a body whose every user message is scaffolding never reaches the judge", files do
      declared = loaded(files, call: :blocking)
      Client.Stub.configure(p_solve: 0.9, notify: self())

      body = %{
        "model" => "ixway/classified",
        "messages" => [%{"role" => "user", "content" => Fixture.reminder_only()}]
      }

      assert {:ranked, @candidates, replay} =
               Classifier.rank(
                 context(session_id: session(), parsed_body: body),
                 @candidates,
                 declared
               )

      assert replay.fallback == :no_ask_in_body
      refute_receive {:classifier_stub, _ask, _opts}, 50
    end

    @tag :on_path
    test "the second request in the same session does not call the judge", files do
      declared = loaded(files, call: :blocking)
      Client.Stub.configure(p_solve: 0.9, notify: self())
      session = session()

      Classifier.rank(context(session_id: session), @candidates, declared)
      assert_receive {:classifier_stub, _ask, _opts}

      assert {:ranked, [@efficient | _rest], replay} =
               Classifier.rank(context(session_id: session), @candidates, declared)

      assert replay.decision_source == :cached_forecast
      refute_receive {:classifier_stub, _ask, _opts}, 50
    end

    @tag :on_path
    test "a client error is a recorded fallback, cached so it is paid once", files do
      declared = loaded(files, call: :blocking)
      Client.Stub.configure(result: {:error, :boom}, notify: self())
      session = session()

      assert {:ranked, @candidates, replay} =
               Classifier.rank(context(session_id: session), @candidates, declared)

      assert replay.fallback == {:client_error, :boom}
      assert_receive {:classifier_stub, _ask, _opts}

      assert {:ranked, @candidates, second} =
               Classifier.rank(context(session_id: session), @candidates, declared)

      assert second.fallback == {:cached_error, :boom}
      refute_receive {:classifier_stub, _ask, _opts}, 50
    end

    @tag :on_path
    test "a timeout is a recorded fallback, never a raise", files do
      declared = loaded(files, call: :blocking)
      Client.Stub.configure(result: {:error, {:transport, :timeout}})

      assert {:ranked, @candidates, replay} =
               Classifier.rank(context(session_id: session()), @candidates, declared)

      assert replay.fallback == {:client_error, {:transport, :timeout}}
    end

    @tag :on_path
    test "a body with no user message falls back rather than forecasting from nothing", files do
      declared = loaded(files, call: :blocking)
      Client.Stub.configure(p_solve: 0.9, notify: self())

      assert {:ranked, @candidates, replay} =
               Classifier.rank(
                 context(session_id: session(), parsed_body: %{"messages" => []}),
                 @candidates,
                 declared
               )

      assert replay.fallback == :no_ask_in_body
      refute_receive {:classifier_stub, _ask, _opts}, 50
    end

    @tag :on_path
    test "consent withdrawn at runtime stands the strategy aside", files do
      declared = loaded(files, call: :blocking)
      Client.Stub.configure(p_solve: 0.9, notify: self())

      # The intent loaded while consent was given. The operator has since
      # taken it away, and a setting is live where an intent load is not.
      System.put_env("IXWAY_ROUTING_CLASSIFIER_ON_PATH", "false")

      assert {:ranked, @candidates, replay} =
               Classifier.rank(context(session_id: session()), @candidates, declared)

      assert replay.fallback == {:consent_withdrawn, "routing.classifier.on_path"}
      refute_receive {:classifier_stub, _ask, _opts}, 50
    end

    @tag :on_path
    test "the deferred timeout is the one the deferred worker gets", files do
      System.put_env("IXWAY_ROUTING_CLASSIFIER_TIMEOUT_DEFERRED_MS", "31000")
      on_exit(fn -> System.delete_env("IXWAY_ROUTING_CLASSIFIER_TIMEOUT_DEFERRED_MS") end)

      _declared = loaded(files, call: :blocking)

      assert Classifier.timeout_ms(:deferred) == 31_000
      assert Classifier.timeout_ms(:blocking) == 2_000
    end
  end

  describe "replay/4" do
    test "reproduces the verdict from the record alone", files do
      declared = loaded(files, threshold: 0.5)
      Cache.put(session(), @intent, {:ok, 0.9}, :deferred)

      assert {:ranked, ranked, recorded} =
               Classifier.rank(context(session_id: session()), @candidates, declared)

      json = recorded |> Jason.encode!() |> Jason.decode!()

      assert {:ranked, ^ranked, replayed} =
               Classifier.replay(json, context(), @candidates, declared)

      assert replayed.verdict == recorded.verdict
      assert replayed.feature_values.p_solve == 0.9
      assert replayed.feature_values.replayed == true
      assert replayed.decision_source == :replayed_forecast
    end

    test "a different threshold is a sweep, not a re-capture", files do
      _loaded = loaded(files)
      recorded = %{"feature_values" => %{"p_solve" => 0.6}}

      assert {:ranked, [@efficient | _rest], _replay} =
               Classifier.replay(recorded, context(), @candidates, opts(files, threshold: 0.5))

      assert {:ranked, [@capable | _rest], _replay} =
               Classifier.replay(recorded, context(), @candidates, opts(files, threshold: 0.7))
    end

    test "declines on a foreign record", files do
      declared = loaded(files)

      assert :fallback =
               Classifier.replay(
                 %{"feature_values" => %{"severity" => 1.0}},
                 context(),
                 @candidates,
                 declared
               )
    end

    test "declines on this strategy's own fallback record", files do
      declared = loaded(files)

      assert {:ranked, @candidates, recorded} =
               Classifier.rank(context(session_id: session()), @candidates, declared)

      json = recorded |> Jason.encode!() |> Jason.decode!()

      assert :fallback = Classifier.replay(json, context(), @candidates, declared)
    end
  end

  # One id per test, stable within it: `Cache.put/4` and `rank/3` have to
  # agree on the key or every assertion here would pass on a miss.
  defp session do
    case Process.get(:classifier_test_session) do
      nil ->
        id = "sess-#{System.unique_integer([:positive])}"
        Process.put(:classifier_test_session, id)
        id

      id ->
        id
    end
  end
end
