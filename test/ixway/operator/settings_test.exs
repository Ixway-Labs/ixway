defmodule Ixway.Operator.SettingsTest do
  use Ixway.DataCase, async: false

  alias Ixway.Intel
  alias Ixway.Observe.{CaptureCodec, Writer}
  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.Backend.HTTP
  alias Ixway.Observe.Sessions
  alias Ixway.Operator.{SettingChange, Settings, SettingsCache}

  test "every registered setting has deliberate copy and a task destination" do
    definitions = Settings.definitions()
    assert length(definitions) == length(Settings.keys())

    for definition <- definitions do
      assert definition.label != ""
      assert definition.description != ""
      refute definition.description =~ "Runtime application behavior"

      assert definition.section in ~w(security gateway routing privacy insights integrations system)

      assert is_boolean(definition.advanced)
    end
  end

  test "a fresh installation allows raw capture and an operator can turn it off" do
    key = "gateway.raw_capture"
    on_exit(fn -> SettingsCache.delete(key) end)
    assert {:ok, %{source: :default, value: true}} = Settings.resolve(key)
    assert {:ok, _} = Settings.put(key, false)
    assert {:ok, %{source: :store, value: false}} = Settings.resolve(key)
  end

  test "extraction defaults describe the same inherited configuration as its consumer" do
    original = Application.get_env(:ixway, Extract)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Extract, original),
        else: Application.delete_env(:ixway, Extract)
    end)

    Application.put_env(:ixway, Extract, backend: :self, model: "configured-model", call_top_n: 7)

    for {key, config_key} <- [
          {"extract.backend", :backend},
          {"extract.model", :model},
          {"extract.call_top_n", :call_top_n}
        ] do
      assert {:ok, %{source: :default, value: value}} = Settings.resolve(key)
      assert value == HTTP.config(config_key)
    end
  end

  test "the extraction size floor accepts zero and positive bytes through every input layer" do
    on_exit(fn ->
      SettingsCache.delete("extract.call_min_bytes")
      System.delete_env("IXWAY_EXTRACT_CALL_MIN_BYTES")
    end)

    assert Settings.cast("extract.call_min_bytes", "0") == {:ok, 0}
    assert Settings.cast("extract.call_min_bytes", "1024") == {:ok, 1024}
    assert {:ok, %{value: 1024}} = Settings.put("extract.call_min_bytes", 1024)
    System.put_env("IXWAY_EXTRACT_CALL_MIN_BYTES", "0")
    assert {:ok, %{source: :environment, value: 0}} = Settings.resolve("extract.call_min_bytes")
    assert {:error, _reason} = Settings.cast("extract.call_min_bytes", "-1")
  end

  test "fingerprint widths must satisfy the packing contract before they can be saved" do
    assert Settings.cast("intel.bits", "256") == {:ok, 256}
    assert Settings.cast("intel.bits", "257") == {:error, :invalid_value}
    assert Settings.put("intel.bits", 257) == {:error, :invalid_value}
  end

  test "automation defaults do not enroll a deployment or replace explicit opt-outs" do
    on_exit(fn -> SettingsCache.delete("routing.batch_scheduling") end)
    assert {:ok, %{value: true, source: :default}} = Settings.resolve("routing.batch_scheduling")
    assert Settings.value!("routing.batches_enabled") == false
    assert Settings.value!("routing.dispatch") == %{}
    assert Settings.value!("routing.profiles") == %{}
    assert Settings.value!("routing.tariff_sources") == %{}
    assert Settings.value!("jobs.inference_batch_concurrency") == 2
    assert {:ok, _} = Settings.put("routing.batch_scheduling", false)
    assert {:ok, %{value: false, source: :store}} = Settings.resolve("routing.batch_scheduling")
    assert {:ok, _} = Settings.reset("routing.batch_scheduling")
    assert Settings.value!("routing.batch_scheduling") == true
  end

  test "blocking judge permissions default on and honor stored opt-outs" do
    keys = ~w(routing.classifier.on_path routing.task_intent.on_path)
    on_exit(fn -> Enum.each(keys, &SettingsCache.delete/1) end)

    for key <- keys do
      assert {:ok, %{source: :default, value: true}} = Settings.resolve(key)
      assert {:ok, %{source: :store, value: false}} = Settings.put(key, false)
      assert {:ok, %{source: :default, value: true}} = Settings.reset(key)
    end
  end

  test "capture compression defaults on and preserves explicit opt-outs" do
    key = "observe.capture_compression"
    env = "IXWAY_CAPTURE_COMPRESSION"
    writer = Application.get_env(:ixway, Writer)
    original_env = System.get_env(env)

    on_exit(fn ->
      SettingsCache.delete(key)

      if writer,
        do: Application.put_env(:ixway, Writer, writer),
        else: Application.delete_env(:ixway, Writer)

      if original_env,
        do: System.put_env(env, original_env),
        else: System.delete_env(env)
    end)

    Application.put_env(:ixway, Writer, Keyword.delete(writer || [], :capture_compression))
    System.delete_env(env)
    SettingsCache.delete(key)

    assert {:ok, %{value: true, source: :default}} = Settings.resolve(key)
    assert CaptureCodec.enabled?()

    assert {:ok, _} = Settings.put(key, false)
    assert {:ok, %{value: false, source: :store}} = Settings.resolve(key)
    refute CaptureCodec.enabled?()

    System.put_env(env, "true")
    assert {:ok, %{value: true, source: :environment}} = Settings.resolve(key)
    assert CaptureCodec.enabled?()

    System.put_env(env, "false")
    assert {:ok, %{value: false, source: :environment}} = Settings.resolve(key)
    refute CaptureCodec.enabled?()

    System.delete_env(env)
    assert {:ok, _} = Settings.reset(key)
    assert CaptureCodec.enabled?()

    Application.put_env(:ixway, Writer, capture_compression: false)
    assert {:ok, %{value: false, source: :default}} = Settings.resolve(key)
    refute CaptureCodec.enabled?()
  end

  test "store values are audited and environment values remain locked above them" do
    env = "IXWAY_INTEL_LADDER_THRESHOLD"
    original = System.get_env(env)
    System.delete_env(env)

    on_exit(fn ->
      if original, do: System.put_env(env, original), else: System.delete_env(env)
      :ets.delete(SettingsCache.table(), "intel.ladder_threshold")
    end)

    assert {:ok, %{value: 0.85, source: :default}} =
             Settings.resolve("intel.ladder_threshold")

    assert {:ok, %{value: 0.9, source: :store}} =
             Settings.put("intel.ladder_threshold", 0.9, nil, "test")

    change = Repo.one!(SettingChange)
    assert change.old_value == nil
    assert change.new_value == %{"value" => 0.9}
    assert change.source == "test"

    System.put_env(env, "0.75")

    assert {:ok, %{value: 0.75, source: :environment}} =
             Settings.resolve("intel.ladder_threshold")

    assert Settings.put("intel.ladder_threshold", 0.8) ==
             {:error, :environment_locked}
  end

  test "unknown and secret-shaped keys cannot become an arbitrary config store" do
    assert Settings.put("extract.api_key", "secret") == {:error, :unknown_setting}
  end

  test "the suite runs with the environment layer scrubbed" do
    # `config/runtime.exs` clears every `IXWAY_*` variable in `:test`, because
    # the environment layer outranks the application env every test seam is
    # installed in — a shell carrying `IXWAY_EXTRACT_BACKEND` took 104
    # unrelated tests red with `{:snooze, 60}` and named no cause. The layer
    # itself still works; the tests just above prove it, by setting what they
    # need themselves.
    leaked = Enum.filter(Settings.environment_variables(), &System.get_env/1)

    assert leaked == [],
           "these settings variables reached the suite from the shell: #{Enum.join(leaked, ", ")}"
  end

  test "every runtime extraction knob and later feature timer takes effect without restart" do
    keys = [
      "extract.backend",
      "extract.escalation",
      "extract.call_top_n",
      "extract.call_tools",
      "extract.thinking",
      "extract.ephemeral",
      "extract.turn_idle_ms",
      "intel.turn_idle_ms",
      "sessions.settle_after_seconds"
    ]

    on_exit(fn -> Enum.each(keys, &:ets.delete(SettingsCache.table(), &1)) end)

    assert {:ok, _} = Settings.put("extract.backend", "ladder")
    assert {:ok, _} = Settings.put("extract.escalation", "self")
    assert {:ok, _} = Settings.put("extract.call_top_n", 7)
    assert {:ok, _} = Settings.put("extract.call_tools", ["Bash", "Agent", "Bash"])
    assert {:ok, _} = Settings.put("extract.thinking", false)
    assert {:ok, _} = Settings.put("extract.ephemeral", true)
    assert {:ok, _} = Settings.put("extract.turn_idle_ms", 45_000)
    assert {:ok, _} = Settings.put("intel.turn_idle_ms", 50_000)
    assert {:ok, _} = Settings.put("sessions.settle_after_seconds", 900)

    assert HTTP.config(:backend) == :ladder
    assert HTTP.config(:escalation) == :self
    assert HTTP.config(:call_top_n) == 7
    assert HTTP.config(:call_tools) == ["Bash", "Agent"]
    assert HTTP.config(:thinking) == false
    assert Extract.ephemeral_tier?()
    assert Extract.turn_idle_ms() == 45_000
    assert Intel.turn_idle_ms() == 50_000
    assert Sessions.settle_after_seconds() == 900

    assert Settings.put("extract.backend", "unknown") == {:error, :invalid_value}
    assert Settings.put("extract.base_url", "file:///tmp/model") == {:error, :invalid_value}
  end

  describe "a node started with Oban queues switched off" do
    test "job concurrency defaults resolve to their fallbacks instead of raising" do
      oban = Application.get_env(:ixway, Oban, [])
      on_exit(fn -> Application.put_env(:ixway, Oban, oban) end)
      Application.put_env(:ixway, Oban, Keyword.put(oban, :queues, false))

      assert is_integer(Settings.value!("jobs.default_concurrency"))
      assert is_integer(Settings.value!("jobs.extract_concurrency"))
    end
  end

  describe "an environment value the setting cannot read" do
    # `Ixway.Shape.enabled?/0` resolves `shaping.enabled` inside the gateway
    # plug, outside the fail-open task, so a raise here was a 500 on every
    # proxied request — including the ones shaping would never have touched,
    # and including `GET /api/admin/settings` and `/settings`, the two
    # surfaces an operator would open to fix it.
    setup do
      on_exit(fn ->
        Enum.each(
          ~w(IXWAY_SHAPING IXWAY_SHAPING_FAMILIES IXWAY_INTEL_LADDER_THRESHOLD
             IXWAY_SESSION_SETTLE_SECONDS IXWAY_EXTRACT_ESCALATION IXWAY_EXTRACT_THINKING
             IXWAY_ROUTING_EXTERNAL_ADVISORY_MIN_INTERVAL_MS IXWAY_ROUTING_UNKNOWN_MODEL),
          &System.delete_env/1
        )
      end)
    end

    for {env, key, raw, reason, fallback} <- [
          {"IXWAY_SHAPING", "shaping.enabled", "2",
           "expected a boolean: true/false, 1/0, yes/no, or on/off", false},
          {"IXWAY_EXTRACT_THINKING", "extract.thinking", "maybe",
           "expected a boolean: true/false, 1/0, yes/no, or on/off", nil},
          {"IXWAY_SESSION_SETTLE_SECONDS", "sessions.settle_after_seconds", "abc",
           "expected a positive integer", 1800},
          {"IXWAY_SESSION_SETTLE_SECONDS", "sessions.settle_after_seconds", "0",
           "expected a positive integer", 1800},
          {"IXWAY_INTEL_LADDER_THRESHOLD", "intel.ladder_threshold", "high", "expected a number",
           0.85},
          # The 0..1 bound was the store layer's alone; both layers apply it now.
          {"IXWAY_INTEL_LADDER_THRESHOLD", "intel.ladder_threshold", "5.0",
           "not a value this setting accepts", 0.85},
          {"IXWAY_ROUTING_EXTERNAL_ADVISORY_MIN_INTERVAL_MS",
           "routing.external.advisory_min_interval_ms", "soon", "expected a positive integer",
           5_000},
          # ADR-0083: this one is read on the request path, under a key
          # default, so a raise here would 404 traffic that routes fine.
          {"IXWAY_ROUTING_UNKNOWN_MODEL", "routing.unknown_model", "maybe",
           "expected one of fail_open, known_only", "fail_open"}
        ] do
      test "#{env}=#{raw} resolves :invalid and falls through, rather than raising" do
        System.put_env(unquote(env), unquote(raw))

        assert {:ok, resolved} = Settings.resolve(unquote(key))
        assert resolved.invalid.env == unquote(env)
        assert resolved.invalid.raw == unquote(raw)
        assert resolved.invalid.reason == unquote(reason)
        # The rejected variable removes itself from the running; it does not
        # change which layer supplied the value.
        assert resolved.source == :default
        assert resolved.value == unquote(Macro.escape(fallback))
      end
    end

    # The footgun that hid a whole benchmark arm: `IXWAY_SHAPING=1` used to
    # resolve invalid and fall to `false`. A boolean setting now reads the
    # forms an operator actually types, case- and space-insensitive.
    for {raw, expected} <- [
          {"1", true},
          {"yes", true},
          {"on", true},
          {"TRUE", true},
          {"  True  ", true},
          {"0", false},
          {"no", false},
          {"off", false},
          {"False", false}
        ] do
      test "IXWAY_SHAPING=#{inspect(raw)} resolves to #{expected} from the environment" do
        System.put_env("IXWAY_SHAPING", unquote(raw))
        assert {:ok, resolved} = Settings.resolve("shaping.enabled")
        assert resolved.value == unquote(expected)
        assert resolved.source == :environment
        refute Map.has_key?(resolved, :invalid)
      end
    end

    test "an enum names what it expected" do
      System.put_env("IXWAY_EXTRACT_ESCALATION", "bogus")

      assert {:ok, %{invalid: %{reason: reason}}} = Settings.resolve("extract.escalation")

      assert reason =~ "expected one of"
      assert reason =~ "anthropic"
    end

    test "an unknown family name is refused on the environment path too, not dropped" do
      # The store layer has always validated the allowlist. The environment
      # layer split on commas and let `Ixway.Shape.family_modules/1` discard
      # anything it did not recognise, so a typo read as "that family is on".
      System.put_env("IXWAY_SHAPING_FAMILIES", "log,no_such_family")

      assert {:ok, resolved} = Settings.resolve("shaping.families")
      assert resolved.invalid.reason == "no such shaping family: no_such_family"
      assert resolved.value == []
    end

    test "a spelled-correctly allowlist still resolves from the environment" do
      System.put_env("IXWAY_SHAPING_FAMILIES", "log,search")

      assert {:ok, %{source: :environment, value: ["log", "search"]}} =
               Settings.resolve("shaping.families")
    end

    test "a compiled-default family name validates, because the set is not static" do
      # `Shape.family_names/0` is `available_families() ++ families()`, and
      # the second half is read from application env at call time.
      install_test_family()

      System.put_env("IXWAY_SHAPING_FAMILIES", "test_squeeze")

      assert {:ok, %{source: :environment, value: ["test_squeeze"]}} =
               Settings.resolve("shaping.families")
    end

    test "list/0 returns every setting rather than raising on the bad one" do
      System.put_env("IXWAY_SHAPING", "2")
      System.put_env("IXWAY_SESSION_SETTLE_SECONDS", "abc")

      settings = Settings.list()

      assert length(settings) == length(Settings.keys())
      assert Enum.count(settings, &Map.has_key?(&1, :invalid)) == 2

      # The admin API serializes this map straight to JSON, so nothing in it
      # may be a term Jason cannot encode — a tuple reason 500s the other
      # surface an operator would open to fix the variable.
      assert {:ok, _json} = Jason.encode(settings)
    end

    test "the compiled default still wins for a caller that keys on it" do
      # `Ixway.Shape.allowed_families/0` matches `source: :default` to fall
      # back to the compiled family list. A rejected variable must not take
      # that branch away from it.
      install_test_family()

      System.put_env("IXWAY_SHAPING_FAMILIES", "no_such_family")

      assert {:ok, %{source: :default, invalid: _}} = Settings.resolve("shaping.families")
      assert Ixway.Shape.allowed_families() == [Ixway.ShapeTestFamily]
    end

    test "the hot-path reader reads the layer below, and reads it as off" do
      System.put_env("IXWAY_SHAPING", "2")

      refute Ixway.Shape.enabled?()
    end

    test "an integer is a legal float, which String.to_float refused" do
      System.put_env("IXWAY_INTEL_LADDER_THRESHOLD", "1")

      assert {:ok, %{source: :environment, value: 1.0}} =
               Settings.resolve("intel.ladder_threshold")
    end

    test "put/4 still refuses while the variable holds the key, however malformed" do
      System.put_env("IXWAY_SHAPING", "2")

      assert Settings.put("shaping.enabled", true) == {:error, :environment_locked}
    end
  end

  defp install_test_family do
    original = Application.fetch_env(:ixway, Ixway.Shape)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:ixway, Ixway.Shape, value)
        :error -> Application.delete_env(:ixway, Ixway.Shape)
      end
    end)

    Application.put_env(:ixway, Ixway.Shape, families: [Ixway.ShapeTestFamily])
  end
end
