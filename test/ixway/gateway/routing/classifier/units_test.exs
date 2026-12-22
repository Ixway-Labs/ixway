defmodule Ixway.Gateway.Routing.Classifier.UnitsTest do
  @moduledoc """
  The four pure-ish pieces the strategy is built out of: the cache, the ask
  projection from a live body, the document loader, and the judge-answer
  decoder. Each is asserted here rather than through `rank/3`, because a
  ranking test that also had to be a redaction test would be neither.
  """

  use ExUnit.Case, async: false

  alias Ixway.ClassifierAskFixture, as: Fixture
  alias Ixway.Gateway.Routing.Classifier.{Ask, Cache, Document, Forecast}

  test "Responses shorthand user messages do not need an explicit message type" do
    assert {:ok, %{opening: "fix parser", latest: "test it"}} =
             Ask.from_body(%{
               "input" => [
                 %{"role" => "developer", "content" => "not an ask"},
                 %{"role" => "user", "content" => "fix parser"},
                 %{"type" => "unknown", "role" => "user", "content" => "not a message"},
                 %{
                   "role" => "user",
                   "content" => [%{"type" => "input_text", "text" => "test it"}]
                 }
               ]
             })
  end

  describe "Cache" do
    setup do
      Cache.reset()
      on_exit(&Cache.reset/0)
      :ok
    end

    test "round-trips a forecast under its session and intent" do
      assert :ok = Cache.put("sess-1", "ixway/auto", {:ok, 0.7}, :deferred)

      assert {:ok, {:ok, 0.7}, written_at, :deferred} = Cache.lookup("sess-1", "ixway/auto")
      assert is_integer(written_at)
    end

    test "keys on the pair, not on either half" do
      Cache.put("sess-1", "ixway/auto", {:ok, 0.7}, :deferred)

      assert :none = Cache.lookup("sess-1", "ixway/other")
      assert :none = Cache.lookup("sess-2", "ixway/auto")
    end

    test "stores a failure so a session pays a broken judge once" do
      Cache.put("sess-1", "ixway/auto", {:error, :timeout}, :blocking)

      assert {:ok, {:error, :timeout}, _at, :blocking} = Cache.lookup("sess-1", "ixway/auto")
    end

    test "applies a verdict broadcast by another node" do
      remote = :"ixway-remote@127.0.0.1"
      written_at = System.system_time(:millisecond)

      send(
        Cache,
        {Cache, remote, {:put, "sess-remote", "ixway/auto", {:ok, 0.61}, written_at, :deferred}}
      )

      # The system message is sent after the update from this process, so it
      # is a deterministic mailbox barrier without a polling sleep.
      :sys.get_state(Cache)

      assert {:ok, {:ok, 0.61}, ^written_at, :deferred} =
               Cache.lookup("sess-remote", "ixway/auto")
    end

    test "publishes local writes for peer caches" do
      :ok = Phoenix.PubSub.subscribe(Ixway.PubSub, "ixway:routing:classifier_cache")

      Cache.put("sess-published", "ixway/auto", {:ok, 0.72}, :blocking)

      assert_receive {Cache, origin,
                      {:put, "sess-published", "ixway/auto", {:ok, 0.72}, written_at, :blocking}}

      assert origin == node()
      assert is_integer(written_at)
    end

    test "a versioned peer snapshot batch cannot replace a newer local verdict" do
      Cache.put("sess-newer", "ixway/auto", {:ok, 0.9}, :blocking)
      {:ok, _verdict, local_at, _source} = Cache.lookup("sess-newer", "ixway/auto")

      send(
        Cache,
        {Cache, :"ixway-remote@127.0.0.1",
         {:snapshot_batch, 1,
          [
            {{"sess-newer", "ixway/auto"}, {:ok, 0.1}, local_at - 1, :deferred,
             :"older@127.0.0.1"}
          ]}}
      )

      :sys.get_state(Cache)

      assert {:ok, {:ok, 0.9}, ^local_at, :blocking} =
               Cache.lookup("sess-newer", "ixway/auto")
    end

    test "a newer peer verdict replaces a cached failure and wins over late snapshots" do
      remote = :"ixway-remote@127.0.0.1"
      key = {"retry", "ixway/auto"}
      Cache.put("retry", "ixway/auto", {:error, :timeout}, :blocking)
      {:ok, _, at, _} = Cache.lookup("retry", "ixway/auto")
      newer = at + 1

      send(Cache, {Cache, remote, {:put, "retry", "ixway/auto", {:ok, 0.8}, newer, :deferred}})

      entries = [
        {key, {:ok, 0.1}, at, at, :blocking, remote},
        {{"legacy", "ixway/auto"}, {:ok, 0.2}, at, :deferred},
        {{"bad", "ixway/auto"}, {:ok, 0.4}, at, :invalid, remote},
        :malformed
      ]

      send(Cache, {Cache, remote, {:snapshot_batch, 2, entries}})
      :sys.get_state(Cache)
      assert {:ok, {:ok, 0.8}, ^newer, :deferred} = Cache.lookup("retry", "ixway/auto")
      assert {:ok, {:ok, 0.2}, ^at, :deferred} = Cache.lookup("legacy", "ixway/auto")
      assert :none = Cache.lookup("bad", "ixway/auto")

      send(Cache, {Cache, remote, :reset})
      :sys.get_state(Cache)
      assert :none = Cache.lookup("retry", "ixway/auto")
    end

    test "a tie is resolved by origin even for failure terms that resemble match variables" do
      at = System.system_time(:millisecond)
      low = :"a@127.0.0.1"
      high = :"z@127.0.0.1"
      failure = {:error, {:"$7", :_}}

      for {origin, verdict} <- [{low, failure}, {high, {:ok, 0.6}}, {low, failure}] do
        send(Cache, {Cache, origin, {:put, "tie", "intent", verdict, at, :deferred}})
      end

      :sys.get_state(Cache)
      assert {:ok, {:ok, 0.6}, ^at, :deferred} = Cache.lookup("tie", "intent")
    end

    test "an upgrade can read and supersede both prior cache row formats" do
      at = System.system_time(:millisecond)
      remote = :"ixway-remote@127.0.0.1"
      table = :ixway_gateway_routing_classifier_cache

      :ets.insert(table, [
        {{"old", "intent"}, {:ok, 0.2}, at, :deferred},
        {{"prior", "intent"}, {:ok, 0.2}, at, :deferred, remote}
      ])

      for session <- ["old", "prior"] do
        assert {:ok, {:ok, 0.2}, ^at, :deferred} = Cache.lookup(session, "intent")
        send(Cache, {Cache, remote, {:put, session, "intent", {:ok, 0.3}, at + 1, :blocking}})
        :sys.get_state(Cache)
        assert {:ok, {:ok, 0.3}, _, :blocking} = Cache.lookup(session, "intent")
      end
    end

    test "a future remote ordering timestamp expires from local arrival time" do
      remote = :"ixway-remote@127.0.0.1"
      now = System.system_time(:millisecond)
      future = now + :timer.hours(24)

      send(
        Cache,
        {Cache, remote, {:put, "future-clock", "ixway/auto", {:ok, 0.61}, future, :deferred}}
      )

      :sys.get_state(Cache)

      assert {:ok, {:ok, 0.61}, ^future, :deferred} = Cache.lookup("future-clock", "ixway/auto")

      # The peer message can wait in the mailbox for more than one clock
      # tick. Sweep relative to its recorded arrival, not the send time.
      [{_, _, ^future, arrived_at, :deferred, ^remote}] =
        :ets.lookup(:ixway_gateway_routing_classifier_cache, {"future-clock", "ixway/auto"})

      assert arrived_at >= now
      assert arrived_at <= System.system_time(:millisecond)
      assert arrived_at < future
      assert Cache.sweep_at(:timer.hours(1), arrived_at + :timer.hours(1)) == 0
      assert Cache.sweep_at(:timer.hours(1), arrived_at + :timer.hours(1) + 1) == 1
      assert :none = Cache.lookup("future-clock", "ixway/auto")
    end

    test "the sweep drops what is older than the ttl and keeps what is not" do
      Cache.put("old", "ixway/auto", {:ok, 0.1}, :deferred)
      Cache.put("new", "ixway/auto", {:ok, 0.9}, :deferred)

      # Sweeping "as of" far enough in the future that everything written now
      # is past a 1ms ttl, without sleeping for it.
      assert Cache.sweep_at(1, System.system_time(:millisecond) + 5_000) == 2
      assert :none = Cache.lookup("old", "ixway/auto")

      Cache.put("new", "ixway/auto", {:ok, 0.9}, :deferred)
      assert Cache.sweep_at(:timer.hours(1), System.system_time(:millisecond)) == 0
      assert {:ok, {:ok, 0.9}, _at, :deferred} = Cache.lookup("new", "ixway/auto")
    end
  end

  describe "Ask.from_body/1" do
    test "takes the first and last user messages, not the ones between" do
      body = %{
        "messages" => [
          %{"role" => "user", "content" => "port the parser"},
          %{"role" => "assistant", "content" => "starting"},
          %{"role" => "user", "content" => "actually just the lexer"},
          %{"role" => "assistant", "content" => "done"},
          %{"role" => "user", "content" => "now add a test"}
        ]
      }

      assert {:ok, ask} = Ask.from_body(body)
      assert ask.opening == "port the parser"
      assert ask.latest == "now add a test"
    end

    test "reads Anthropic content blocks and ignores the non-text ones" do
      body = %{
        "messages" => [
          %{
            "role" => "user",
            "content" => [
              %{"type" => "text", "text" => "fix the build"},
              %{"type" => "tool_result", "tool_use_id" => "t1", "content" => "boom"}
            ]
          }
        ]
      }

      assert {:ok, %{opening: "fix the build", latest: "fix the build"}} = Ask.from_body(body)
    end

    test "redacts before the text can leave the process" do
      body = %{
        "messages" => [
          %{"role" => "user", "content" => "mail the report to ada@example.com"}
        ]
      }

      assert {:ok, ask} = Ask.from_body(body)
      refute ask.opening =~ "ada@example.com"
      assert ask.opening =~ "[PII:"
    end

    test "truncates each side to the cap" do
      # Prose, not a long run of one letter: `Redact` collapses the latter to
      # a placeholder and the test would then be measuring the scrubber.
      long = String.duplicate("fix the parser and then run the tests. ", 200)
      assert String.length(long) > Ask.max_chars()
      body = %{"messages" => [%{"role" => "user", "content" => long}]}

      assert {:ok, ask} = Ask.from_body(body)
      assert String.length(ask.opening) == Ask.max_chars()
    end

    test "declines a body with no user text at all" do
      assert :error = Ask.from_body(%{"messages" => []})

      assert :error =
               Ask.from_body(%{"messages" => [%{"role" => "assistant", "content" => "hi"}]})

      assert :error = Ask.from_body(%{"input" => []})
      assert :error = Ask.from_body(nil)
    end

    test "projects Codex Responses user messages while ignoring developer and tools" do
      body = %{
        "input" => [
          %{"type" => "additional_tools", "tools" => [%{"tools" => [%{"name" => "shell"}]}]},
          %{"type" => "message", "role" => "developer", "content" => "never an ask"},
          %{
            "type" => "message",
            "role" => "user",
            "content" => [%{"type" => "input_text", "text" => "fix the response parser"}]
          },
          %{"type" => "function_call", "name" => "shell", "arguments" => "{}"},
          %{"type" => "function_call_output", "output" => "tool output"},
          %{"type" => "message", "role" => "user", "content" => "and add coverage"}
        ]
      }

      assert {:ok, %{opening: "fix the response parser", latest: "and add coverage"}} =
               Ask.from_body(body)
    end

    test "skips a scaffolding-only message and opens on the next real one" do
      body = %{
        "messages" => [
          %{"role" => "user", "content" => Fixture.reminder_only()},
          %{"role" => "assistant", "content" => "ok"},
          %{"role" => "user", "content" => "port the parser"}
        ]
      }

      assert {:ok, ask} = Ask.from_body(body)
      assert ask.opening == "port the parser"
      assert ask.latest == "port the parser"
    end

    test "declines a body whose every user message is scaffolding" do
      body = %{
        "messages" => [
          %{"role" => "user", "content" => Fixture.reminder_only()},
          %{"role" => "user", "content" => Fixture.reminder_only()}
        ]
      }

      assert :error = Ask.from_body(body)
    end
  end

  describe "Ask scaffolding (ADR-0089)" do
    test "the measured Claude Code opening yields the 72-character ask" do
      message = Fixture.opening_message()

      # The proportions the correction was written from, asserted so the
      # fixture cannot drift away from what was measured.
      assert String.length(message) == 38_387
      assert String.length(Fixture.ask()) == 72

      body = %{"messages" => [%{"role" => "user", "content" => message}]}

      assert {:ok, ask} = Ask.from_body(body)
      assert ask.opening == Fixture.ask()
      assert String.length(ask.opening) == 72
    end

    test "a message that is scaffolding and nothing else is not an ask" do
      refute Ask.ask?(Fixture.reminder_only())
      assert Ask.strip_scaffolding(Fixture.reminder_only()) == ""

      assert Ask.new(Fixture.reminder_only(), "ship it") == {:error, :scaffolding_only}
      assert Ask.new("ship it", Fixture.reminder_only()) == {:error, :scaffolding_only}
    end

    test "interleaved reminders leave the surrounding prose, in order" do
      text =
        "first, read the log. " <>
          Fixture.reminder(60) <>
          " then summarise it. " <> Fixture.reminder(60) <> " and stop."

      stripped = Ask.strip_scaffolding(text)

      refute stripped =~ "system-reminder"
      refute stripped =~ "not a request from the user"
      assert stripped =~ ~r/first, read the log\..*then summarise it\..*and stop\./s
    end

    test "a wrapper no harness on the list uses is left where it is" do
      text = "<codex-reminder>keep going</codex-reminder> ship the patch"

      assert Ask.strip_scaffolding(text) == text
      assert Ask.ask?(text)
    end

    test "an unterminated wrapper removes nothing" do
      text = "<system-reminder> ship the patch"

      assert Ask.strip_scaffolding(text) == text
    end

    test "the cap applies after the strip, not before it" do
      # Substantive and over the cap: still capped, because stripping is not
      # an escape from the cost bound.
      long = String.duplicate("fix the parser and then run the tests. ", 200)
      assert String.length(long) > Ask.max_chars()

      assert {:ok, capped} = Ask.new(long, long)
      assert String.length(capped.opening) == Ask.max_chars()

      # 38k of scaffolding around a 72-character ask: nothing is capped,
      # because there are 72 characters left by the time the cap is reached.
      assert {:ok, ask} = Ask.new(Fixture.opening_message(), "Tool loaded.")
      assert ask.opening == Fixture.ask()
      assert ask.latest == "Tool loaded."
    end

    test "a local-command caveat is removed and the ask behind it survives" do
      body = %{
        "messages" => [
          %{
            "role" => "user",
            "content" => Fixture.caveat() <> "\ngo over the last two weeks of CI failures"
          }
        ]
      }

      assert {:ok, ask} = Ask.from_body(body)
      assert ask.opening == "go over the last two weeks of CI failures"
      refute ask.opening =~ "Caveat"
      refute ask.opening =~ "local-command-caveat"
    end

    test "a message that is only a local-command caveat is not an ask" do
      refute Ask.ask?(Fixture.caveat())
      assert Ask.strip_scaffolding(Fixture.caveat()) == ""

      body = %{"messages" => [%{"role" => "user", "content" => Fixture.caveat()}]}
      assert :error = Ask.from_body(body)
    end

    test "a caveat, then a command's output, then the ask leaves only the ask" do
      # The arrival shape of a `!`-prefixed command: the caveat introduces the
      # turn, the command's output follows it, and the user's own words come
      # last.
      body = %{
        "messages" => [
          %{
            "role" => "user",
            "content" =>
              Fixture.caveat() <>
                "\n" <> Fixture.stdout() <> "\nwhich of those files is stale?"
          }
        ]
      }

      assert {:ok, ask} = Ask.from_body(body)
      assert ask.opening == "which of those files is stale?"
      refute ask.opening =~ "Caveat"
      refute ask.opening =~ "mix.exs"
      refute ask.opening =~ "local-command"
    end

    test "a caveat and a command's output with nothing else is not an ask" do
      turn = Fixture.caveat() <> "\n" <> Fixture.stdout()

      refute Ask.ask?(turn)
      assert Ask.strip_scaffolding(turn) == ""
      assert :error = Ask.from_body(%{"messages" => [%{"role" => "user", "content" => turn}]})
    end

    test "a task slash command preserves its name and args but drops its boilerplate message" do
      turn =
        Fixture.command(
          "/review",
          "Review is analyzing the current branch.",
          "focus on the authentication boundary"
        )

      assert Ask.strip_scaffolding(turn) == "/review focus on the authentication boundary"
      assert {:ok, ask} = Ask.from_body(%{"messages" => [%{"role" => "user", "content" => turn}]})
      assert ask.opening == "/review focus on the authentication boundary"
    end

    test "a repeated command trio is unwrapped independently and idempotently" do
      turn =
        Fixture.command("/review", "boilerplate one", "the router") <>
          "\n" <> Fixture.command("/test", "boilerplate two", "the gateway")

      once = Ask.strip_scaffolding(turn)

      assert once == "/review the router\n/test the gateway"
      assert Ask.strip_scaffolding(once) == once
    end

    test "an empty task-command args keeps the command name as the ask" do
      turn = Fixture.command("/review", "Review the current branch.", "")

      assert Ask.strip_scaffolding(turn) == "/review"
      assert Ask.ask?(turn)
    end

    test "the model command is control-only and is skipped for a later ask" do
      model = Fixture.command("/model", "Set model", "opus")

      refute Ask.ask?(model)

      body = %{
        "messages" => [
          %{"role" => "user", "content" => model},
          %{"role" => "user", "content" => "fix the routing regression"}
        ]
      }

      assert {:ok, ask} = Ask.from_body(body)
      assert ask.opening == "fix the routing regression"
      assert ask.latest == "fix the routing regression"
    end

    test "an unknown command remains an ask when it carries task args" do
      turn = Fixture.command("/future-command", "Generated status", "ship the parser fix")

      assert Ask.strip_scaffolding(turn) == "/future-command ship the parser fix"
      assert Ask.ask?(turn)
    end

    test "unknown, malformed, and literal XML remain untouched" do
      unknown = "<command-extra>keep this</command-extra>"
      malformed = "<command-name>/review</command-name><command-message>unfinished"
      literal = "Explain `<command-name>` as literal text"
      complete_literal = Fixture.command("not a slash command", "message", "args")

      assert Ask.strip_scaffolding(unknown) == unknown
      assert Ask.strip_scaffolding(malformed) == malformed
      assert Ask.strip_scaffolding(literal) == literal
      assert Ask.strip_scaffolding(complete_literal) == complete_literal
    end

    test "a command trio nested in command args remains literal and idempotent" do
      nested = Fixture.command("/test", "Run tests.", "the parser")
      turn = Fixture.command("/review", "Review the branch.", "Explain #{nested} literally")

      assert Ask.strip_scaffolding(turn) == turn
      assert turn |> Ask.strip_scaffolding() |> Ask.strip_scaffolding() == turn
    end

    test "command wrappers are removed before redaction and the cap" do
      secret = "sk-live-" <> String.duplicate("x", 32)
      args = secret <> " " <> String.duplicate("bounded task words ", 300)
      turn = Fixture.command("/review", String.duplicate("boilerplate", 500), args)

      assert {:ok, ask} = Ask.new(turn, turn)
      assert String.length(ask.opening) == Ask.max_chars()
      assert String.starts_with?(ask.opening, "/review ")
      refute ask.opening =~ "boilerplate"
      refute ask.opening =~ secret
    end

    test "the ask revision names this projection" do
      assert Ask.ask_revision() == "ask@6"
    end
  end

  describe "Document" do
    setup do
      tmp = Path.join(System.tmp_dir!(), "doc-#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      path = Path.join(tmp, "card.md")

      on_exit(fn ->
        Document.forget(path)
        File.rm_rf!(tmp)
      end)

      %{path: path, tmp: tmp}
    end

    test "loads, hashes and parks a file", %{path: path} do
      File.write!(path, "the card")

      assert {:ok, loaded} = Document.load(path)
      assert loaded.text == "the card"
      assert loaded.revision == Document.revision("the card")
      assert {:ok, ^loaded} = Document.fetch(path)
    end

    test "a rewritten card is a new revision", %{path: path} do
      File.write!(path, "v1")
      {:ok, first} = Document.load(path)

      File.write!(path, "v2")
      {:ok, second} = Document.load(path)

      refute first.revision == second.revision
      assert {:ok, ^second} = Document.fetch(path)
    end

    test "refuses a missing file", %{tmp: tmp} do
      assert {:error, message} = Document.load(Path.join(tmp, "absent.md"))
      assert message =~ "cannot read"
    end

    test "refuses an empty one", %{path: path} do
      File.write!(path, "")
      assert {:error, message} = Document.load(path)
      assert message =~ "is empty"
    end

    test "refuses a path that is not one" do
      assert {:error, _message} = Document.load(nil)
      assert {:error, _message} = Document.load("")
    end

    # A saved topology names the shipped pair as `priv/routing/classifier/…`,
    # which a dev checkout reads from its cwd. A release runs from
    # `/opt/ixway`, where that path is `lib/ixway-<vsn>/priv/…`, and a failed
    # read there raises out of `Registry` boot and takes the node down.
    test "a dev-relative shipped path resolves from a cwd that lacks it", %{tmp: tmp} do
      relative = "priv/routing/classifier/prompt.md"
      on_exit(fn -> Document.forget(relative) end)

      assert {:ok, loaded} = File.cd!(tmp, fn -> Document.load(relative) end)
      assert loaded.text == File.read!(Document.shipped(:prompt))
      assert loaded.path == relative
      assert {:ok, ^loaded} = Document.fetch(relative)
    end

    test "a relative path the cwd has is read from the cwd", %{tmp: tmp} do
      relative = "priv/routing/classifier/prompt.md"
      on_exit(fn -> Document.forget(relative) end)
      File.mkdir_p!(Path.join(tmp, "priv/routing/classifier"))
      File.write!(Path.join(tmp, relative), "an operator prompt")

      assert {:ok, loaded} = File.cd!(tmp, fn -> Document.load(relative) end)
      assert loaded.text == "an operator prompt"
    end

    test "a relative path in neither place is refused", %{tmp: tmp} do
      assert {:error, message} =
               File.cd!(tmp, fn -> Document.load("priv/routing/classifier/absent.md") end)

      assert message =~ "cannot read priv/routing/classifier/absent.md"
    end

    test "fetching a path nothing loaded is a miss, not a read", %{tmp: tmp} do
      path = Path.join(tmp, "never-loaded.md")
      File.write!(path, "present on disk, absent from the memo")

      assert :error = Document.fetch(path)
    end

    test "the shipped starting pair is readable and is what it claims to be" do
      assert {:ok, prompt} = Document.load(Document.shipped(:prompt))
      assert prompt.text =~ "p_solve"

      assert {:ok, card} = Document.load(Document.shipped(:card))
      assert card.text =~ "starting point"
      assert card.text =~ "Unsupported"
    end
  end

  describe "Forecast.decode/1" do
    test "reads a bare object" do
      assert {:ok, %{p_solve: 0.72, crux: "the ask is one line"}} =
               Forecast.decode(~s({"p_solve": 0.72, "crux": "the ask is one line"}))
    end

    test "reads one wrapped in a fence and prose" do
      answer = """
      Here is my forecast:

      ```json
      {"p_solve": 0.2, "crux": "needs a hypothesis"}
      ```
      """

      assert {:ok, %{p_solve: 0.2}} = Forecast.decode(answer)
    end

    test "accepts the bounds and an integer" do
      assert {:ok, %{p_solve: low}} = Forecast.decode(~s({"p_solve": 0}))
      assert low == 0.0
      assert {:ok, %{p_solve: high}} = Forecast.decode(~s({"p_solve": 1}))
      assert high == 1.0
    end

    test "refuses a number outside the unit interval rather than clamping it" do
      assert {:error, :unparseable_forecast} = Forecast.decode(~s({"p_solve": 1.4}))
      assert {:error, :unparseable_forecast} = Forecast.decode(~s({"p_solve": -0.1}))
    end

    test "refuses everything that is not a forecast" do
      assert {:error, :unparseable_forecast} = Forecast.decode(~s({"crux": "no number"}))
      assert {:error, :unparseable_forecast} = Forecast.decode(~s({"p_solve": "high"}))
      assert {:error, :unparseable_forecast} = Forecast.decode("I would use the big model")
      assert {:error, :unparseable_forecast} = Forecast.decode("")
      assert {:error, :unparseable_forecast} = Forecast.decode(nil)
    end

    test "an absent or empty crux is nil, never an empty string" do
      assert {:ok, %{crux: nil}} = Forecast.decode(~s({"p_solve": 0.5}))
      assert {:ok, %{crux: nil}} = Forecast.decode(~s({"p_solve": 0.5, "crux": ""}))
    end
  end
end
