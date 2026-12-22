defmodule Ixway.Setup.ReadinessTest do
  @moduledoc """
  Each Setup row in each of its states. A row is read from live state where a
  test can stage that state (the registry, settings, keys, prices, recorded
  decisions and the org tree), and from `build/2` where it cannot: this
  node's queue set, a mail credential, an environment value its setting
  cannot read. The registry, settings and price table are node-global, so the
  module is not async.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Backend, Intent, Keys, Registry}
  alias Ixway.Gateway.Routing.Stage
  alias Ixway.Observe.{Overview, RequestRecord}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Org
  alias Ixway.Pricing.Table
  alias Ixway.Setup.Readiness

  setup do
    snapshot = Registry.snapshot()
    on_exit(fn -> Registry.restore(snapshot) end)
    :ok
  end

  describe "where each row is changed" do
    test "every row names a Configure area, and a setting's row follows the setting" do
      for id <- Readiness.ids(), do: assert({_area, _tab} = Readiness.where(id))

      assert Readiness.where(:data) == {"data", nil}
      assert Readiness.where(:labeling) == {"intelligence", nil}
      assert Readiness.where(:sign_in) == {"access", "security"}
      assert Readiness.where(:client_keys) == {"access", "credentials"}
      assert Readiness.where(:routing_profiles) == {"routing", "profiles"}
    end

    test "the report lists what needs attention first, then what is not set" do
      put_backend("setup-cloud", ["setup-a", "setup-priced"])
      price("setup-priced", "setup-cloud")

      %{rows: rows} = Readiness.report([:providers, :mail, :pricing, :data])

      assert Enum.map(rows, &{&1.id, &1.state}) == [
               pricing: :attention,
               mail: :not_set,
               providers: :ready,
               data: :ready
             ]
    end
  end

  describe "Providers" do
    test "not set with no provider" do
      assert %{state: :not_set, detail: detail} = Readiness.row(:providers)
      assert detail =~ "No provider yet"
    end

    test "ready names the providers and counts their models" do
      put_backend("setup-cloud", ["setup-a", "setup-b"])
      put_backend("setup-other", ["setup-b"])

      assert %{state: :ready, detail: detail} = Readiness.row(:providers)
      assert detail == "setup-cloud · setup-other — 2 providers, 2 models enabled."
    end

    test "a disabled provider is not counted" do
      put_backend("setup-cloud", ["setup-a"], lifecycle: :disabled)
      assert %{state: :not_set} = Readiness.row(:providers)
    end

    test "a catalogue warning needs attention, in words" do
      row =
        Readiness.build(:providers, %{
          backends: ["codex"],
          models: 0,
          warnings: [
            %{code: "backend_serves_no_models", backends: ["codex"]},
            %{code: "empty_model_catalogue", backends: ["codex"]}
          ]
        })

      assert row.state == :attention

      assert row.detail ==
               "codex serves no models: declare its model ids. 1 more problem needs attention."
    end
  end

  describe "Client keys" do
    test "not set until a client key exists; ixway's own keys do not count" do
      {:ok, _key, _token} = Keys.create_key(%{name: unique("ask"), role: "extraction"})
      assert %{state: :not_set} = Readiness.row(:client_keys)
    end

    test "ready says when the last request arrived" do
      {:ok, key, _token} = Keys.create_key(%{name: unique("client")})
      assert %{state: :ready, detail: detail} = Readiness.row(:client_keys)
      assert detail =~ "1 key issued; no request has arrived yet."

      seed_request(key, at: 120)
      assert %{detail: detail} = Readiness.row(:client_keys)
      assert detail == "1 key issued; the last request arrived 2 minutes ago."
    end

    # ADR-0271: a project whose requests pass through unchanged is named.
    test "says how many projects are observe-only" do
      {:ok, _key, _token} = Keys.create_key(%{name: unique("client")})

      {:ok, project} =
        Ixway.Execution.create_project(%{slug: unique("observe"), name: unique("observe")})

      project |> Ecto.Changeset.change(observe_only: true) |> Repo.update!()

      assert %{state: :ready, detail: detail} = Readiness.row(:client_keys)

      assert detail ==
               "1 key issued; no request has arrived yet. " <>
                 "1 project is observe-only: its requests pass through unchanged."
    end
  end

  describe "Pricing" do
    test "not set while no prices are loaded, with Load prices" do
      put_backend("setup-cloud", ["setup-a"])

      assert %{state: :not_set, action: :load_prices, detail: detail} = Readiness.row(:pricing)
      assert detail =~ "No prices loaded"
    end

    test "needs attention for an unpriced model, and is ready once it is priced" do
      model = unique("setup-model")
      put_backend("setup-cloud", [model, "setup-priced"])
      price("setup-priced", "setup-cloud")

      assert %{state: :attention, action: :load_prices, detail: detail} = Readiness.row(:pricing)
      assert detail =~ "1 model unpriced, so their spend shows as —: #{model}."

      price(model, "setup-cloud")
      assert %{state: :ready, action: nil, detail: detail} = Readiness.row(:pricing)
      assert detail == "Every model is priced (2 models)."
    end

    test "a self-hosted engine names the local pricing policy" do
      put_backend("setup-ollama", ["llama"], engine: :ollama)

      assert %{
               state: :ready,
               area: "pricing",
               detail:
                 "setup-ollama uses local token pricing. Local tokens without a declared rate: $0 by policy."
             } =
               Readiness.row(:pricing)

      {:ok, _} = Settings.put("pricing.local_tokens", "unpriced")
      on_exit(fn -> :ets.delete(SettingsCache.table(), "pricing.local_tokens") end)

      assert %{state: :attention, detail: detail} = Readiness.row(:pricing)
      assert detail =~ "unpriced until you declare a rate"
      assert detail =~ "requests to 1 local model settle unpriced: llama."
    end

    test "not set, with nothing to load, before any provider" do
      assert %{state: :not_set, action: nil} = Readiness.row(:pricing)
    end
  end

  describe "Routing profiles" do
    test "not set with no profile" do
      assert %{state: :not_set} = Readiness.row(:routing_profiles)
    end

    test "ready counts Enforced and Shadow profiles" do
      put_intent("ixway/setup-a", :enforce)
      put_intent("ixway/setup-b", :shadow)

      assert %{state: :ready, detail: "2 profiles: 1 Enforced, 1 Shadow."} =
               Readiness.row(:routing_profiles)
    end

    test "an Enforced profile that declines most of its requests needs attention" do
      {:ok, key, _token} = Keys.create_key(%{name: unique("routing")})
      put_intent("ixway/setup-judged", :enforce)

      for _ <- 1..9, do: seed_decision(key, "ixway/setup-judged", "cached_error")
      seed_decision(key, "ixway/setup-judged", nil)

      assert %{state: :attention, action: {:open_profile, "ixway/setup-judged"}, detail: detail} =
               Readiness.row(:routing_profiles)

      assert detail ==
               "ixway/setup-judged is Enforced but decided 1 of 10 requests in the last 7 days " <>
                 "(most often: cached error), so the rest used declared order."
    end

    test "a profile that decides, or has too few requests to read, is not flagged" do
      {:ok, key, _token} = Keys.create_key(%{name: unique("routing")})
      put_intent("ixway/setup-judged", :enforce)

      for _ <- 1..9, do: seed_decision(key, "ixway/setup-judged", "cached_error")
      assert %{state: :ready} = Readiness.row(:routing_profiles)

      for _ <- 1..12, do: seed_decision(key, "ixway/setup-judged", nil)
      assert %{state: :ready} = Readiness.row(:routing_profiles)
    end
  end

  describe "Routing policy" do
    test "not set with no default anywhere" do
      assert %{state: :not_set, detail: detail} = Readiness.row(:routing_policy)
      assert detail =~ "No organization default."
    end

    test "ready names the organization default and counts the rest" do
      put_intent("ixway/setup-auto", :shadow)
      {:ok, root} = Org.create_unit(%{name: unique("Org"), default_intent: "ixway/setup-auto"})

      {:ok, _team} =
        Org.create_unit(%{name: "Team", parent_id: root.id, default_intent: "ixway/setup-auto"})

      {:ok, _key, _token} =
        Keys.create_key(%{name: unique("routed"), default_intent: "ixway/setup-auto"})

      assert %{state: :ready, detail: detail} = Readiness.row(:routing_policy)
      assert detail == "Organization default: ixway/setup-auto; 1 key, 1 team set their own."
    end

    test "a default naming no profile needs attention" do
      {:ok, _key, _token} =
        Keys.create_key(%{name: "setup-dangling", default_intent: "ixway/setup-gone"})

      assert %{state: :attention, detail: detail} = Readiness.row(:routing_policy)

      assert detail =~
               "The key default setup-dangling → ixway/setup-gone names no routing profile"
    end
  end

  describe "Mail" do
    test "the test adapter is not set: nothing is delivered" do
      assert %{state: :not_set, detail: detail} = Readiness.row(:mail)
      assert detail =~ "never sent"
    end

    test "the log adapter, a provider without a key, and a provider with one" do
      mail = %{
        adapter: "log",
        from: "ops@example.com",
        domain: nil,
        credential?: false,
        invalid: []
      }

      assert %{
               state: :not_set,
               detail: "Invitations and sign-in links go to the private operator mailbox."
             } =
               Readiness.build(:mail, mail)

      assert %{state: :attention, detail: detail} =
               Readiness.build(:mail, %{mail | adapter: "sendgrid"})

      assert detail == "SendGrid is chosen but has no API key, so no mail is delivered."

      assert %{state: :attention} =
               Readiness.build(:mail, %{mail | adapter: "mailgun", credential?: true})

      assert %{state: :ready, detail: "Resend is configured to send from ops@example.com."} =
               Readiness.build(:mail, %{mail | adapter: "resend", credential?: true})
    end

    test "an environment value its setting cannot read needs attention" do
      row =
        Readiness.build(:mail, %{
          adapter: "log",
          invalid: [%{env: "MAILER_ADAPTER", raw: "smtp", reason: "not an option"}]
        })

      assert row.state == :attention
      assert row.detail =~ "MAILER_ADAPTER holds a value ixway cannot read"
    end
  end

  describe "optional Intelligence" do
    test "nothing chosen is optional and offers setup, read live" do
      assert %{state: :not_set, detail: detail} = Readiness.row(:labeling)
      assert detail =~ "Optional"
    end

    test "a chosen backend with no queue on this node needs attention" do
      put_setting("extract.backend", "openai")
      put_setting("extract.model", "qwen3-coder:30b")
      put_setting("extract.base_url", "http://127.0.0.1:11434/v1")

      assert %{state: :attention} = Readiness.row(:labeling)
    end

    test "one selected feature suffices, and a broken selection remains actionable" do
      alias Ixway.Intelligence.Readiness, as: Intelligence

      features = [
        %{id: "labels", state: :ready},
        %{id: "ask", state: :off},
        %{id: "explore", state: :off}
      ]

      assert %{state: :ready} =
               Readiness.build(:labeling, %{state: Intelligence.summarize(features)})

      assert :needs_setup =
               Intelligence.summarize([%{id: "routing", state: :needs_setup} | features])

      assert :off = Intelligence.summarize([%{id: "explore", state: :ready}])
    end
  end

  describe "Data & privacy" do
    test "ready with capture off, then attention when bodies are kept forever" do
      put_setting("gateway.raw_capture", false)
      assert %{state: :ready, detail: detail} = Readiness.row(:data)
      assert detail == "Raw capture off; stored content kept until deleted."

      put_setting("gateway.raw_capture", true)
      put_setting("retention.forget_content_days", 90)

      assert %{state: :ready, detail: detail} = Readiness.row(:data)
      assert detail == "Raw capture on, kept 30 days; stored content forgotten after 90 days."

      put_setting("retention.raw_capture_days", nil)
      assert %{state: :attention, detail: detail} = Readiness.row(:data)
      assert detail =~ "kept indefinitely"
    end
  end

  describe "Sign-in" do
    test "shows the effective browser inactivity timeout, maximum age, and SSO status" do
      assert %{state: :ready, detail: detail} = Readiness.row(:sign_in)

      assert detail ==
               "Browser sessions expire after 1 hour of inactivity or 12 hours from sign-in. Single sign-on is not configured."

      put_setting("security.browser_session_idle_minutes", 30)

      assert %{detail: "Browser sessions expire after 30 minutes of inactivity" <> _} =
               Readiness.row(:sign_in)
    end
  end

  describe "the path to a first successful client request" do
    test "a key and a successful unpriced request complete separate steps" do
      assert states() == [provider: :next, client: :todo, first_request: :todo]
      put_backend("setup-cloud", ["setup-a"])
      {:ok, key, _token} = Keys.create_key(%{name: unique("client")})
      assert states() == [provider: :done, client: :done, first_request: :next]
      {:ok, internal, _token} = Keys.create_key(%{name: unique("internal"), role: "extraction"})
      seed_request(internal, at: 30)
      seed_request(key, at: 30, interrupted: true)
      seed_request(key, at: 30, status: "upstream_error")
      assert states() == [provider: :done, client: :done, first_request: :next]
      :ok = Overview.reconcile()
      refute Overview.successful_client_request?()

      seed_request(key, at: 30)
      assert Enum.all?(states(), fn {_id, state} -> state == :done end)
      refute Overview.successful_client_request?()
      :ok = Overview.reconcile()
      assert Enum.all?(Readiness.notification_path(), &(&1.state == :done))
      refute Readiness.complete?()

      # A retained success can age out; the shell must follow the ledger again.
      Repo.delete_all(from r in RequestRecord, where: r.virtual_key_id == ^key.id)
      :ok = Overview.reconcile()
      refute Overview.successful_client_request?()
    end
  end

  defp states, do: for(step <- Readiness.report([]).path, do: {step.id, step.state})

  defp put_backend(id, models, opts \\ []) do
    :ok =
      Registry.put_backend(
        struct(
          %Backend{id: id, provider: :anthropic, dialect: :anthropic, models: models},
          opts
        )
      )
  end

  defp put_intent(name, mode) do
    :ok =
      Registry.put_intent(%Intent{
        name: name,
        capability: :standard,
        targets: [%{backend: "setup-cloud", model: "setup-a"}],
        strategy: {Stage, []},
        mode: mode
      })
  end

  defp price(model, backend_id) do
    {:ok, 2} =
      Table.put_rows(
        for usage_type <- ~w(input output) do
          %{
            pattern: model,
            backend_id: backend_id,
            usage_type: usage_type,
            usd_per_million: "1",
            effective_from: ~U[2026-01-01 00:00:00Z],
            provenance: "override",
            source_ref: "setup-readiness-test"
          }
        end
      )
  end

  defp seed_decision(key, intent, fallback) do
    seed_request(key,
      at: 60,
      decision: %{
        "intent" => intent,
        "reason" => "strategy",
        "selected" => %{"backend" => "setup-cloud", "model" => "setup-a"},
        "strategy" => %{
          "module" => "Ixway.Gateway.Routing.Stage",
          "mode" => "enforce",
          "replay" => %{"fallback" => fallback},
          "ranked" => [],
          "agrees" => true
        }
      }
    )
  end

  defp seed_request(key, attrs) do
    unique = System.unique_integer([:positive])

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(Ecto.UUID.generate()),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "setup-#{unique}",
        session_source: "client_header",
        resolved_model: "setup-a",
        status: Keyword.get(attrs, :status, "ok"),
        requested_at: DateTime.add(DateTime.utc_now(), -Keyword.fetch!(attrs, :at), :second),
        usage: %{"input_tokens" => 10, "output_tokens" => 5},
        request_class: "main",
        in_thread: true,
        unpriced: is_nil(attrs[:cost_usd]),
        cost_usd: attrs[:cost_usd],
        interrupted: Keyword.get(attrs, :interrupted, false),
        policy_source: "test",
        routing_decision: attrs[:decision],
        idempotency_key: :crypto.hash(:sha256, "setup-#{unique}"),
        chain_id: "setup-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "setup-row-#{unique}"),
        hash_version: 1,
        first_block_hash: :crypto.hash(:sha256, "setup-block-#{unique}"),
        inserted_at: DateTime.utc_now()
      }
    ])
  end

  # The settings cache is node-global and outlives the sandbox's rollback, so
  # each put restores the cached rows it replaced.
  defp put_setting(key, value) do
    table = SettingsCache.table()
    cached = :ets.lookup(table, key)

    on_exit(fn ->
      :ets.delete(table, key)
      Enum.each(cached, &:ets.insert(table, &1))
    end)

    {:ok, _} = Settings.put(key, value, nil, "setup-readiness-test")
  end

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"
end
