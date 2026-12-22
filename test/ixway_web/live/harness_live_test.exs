defmodule IxwayWeb.HarnessLiveTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Execution.{Credential, Project}
  alias Ixway.Gateway.{Key, Keys, Registry}
  alias Ixway.Repo

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "harness-live-test",
          dialect: :anthropic,
          engine: :ollama,
          base_url: "http://127.0.0.1:11434",
          auth: :none,
          models: ["live-harness-model"],
          priority: 10
        },
        %{
          id: "client-login-only",
          dialect: :anthropic,
          base_url: "https://api.anthropic.com",
          auth: :client_passthrough,
          models: ["claude-client-login-only"],
          priority: 20
        }
      ],
      aliases: [],
      intents: [],
      baseline: nil
    )

    :ok = Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  describe "signed in" do
    setup :register_and_log_in_user

    test "new-key choices offer the current person's pool and hide someone else's", %{
      conn: conn,
      user: user
    } do
      other = Ixway.AccountsFixtures.user_fixture()
      config = Application.get_env(:ixway, Ixway.Gateway)
      [backend | _] = config[:backends]

      backend =
        Map.merge(backend, %{
          provider: :anthropic,
          auth: {:api_key, "synthetic-personal-harness"},
          subscription: %{"quota" => "optional"}
        })

      personal = fn name, owner ->
        %{
          name: name,
          capability: :standard,
          targets: [%{backend: backend.id, model: "live-harness-model"}],
          subscription_pool: %{
            "type" => "anthropic:subscription",
            "scope" => "user",
            "scope_id" => owner
          },
          strategy: {Ixway.Gateway.Routing.Pool, []}
        }
      end

      Application.put_env(
        :ixway,
        Ixway.Gateway,
        Keyword.merge(config,
          backends: [backend],
          intents: [
            personal.("ixway/my-personal-pool", user.id),
            personal.("ixway/their-personal-pool", other.id)
          ]
        )
      )

      Registry.reload()
      {:ok, view, _} = live(conn, ~p"/me/keys/connect")
      assert has_element?(view, ~s(option[value="ixway/my-personal-pool"]))
      refute has_element?(view, ~s(option[value="ixway/their-personal-pool"]))
    end

    test "does not turn catalogue order into an implicit model default", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/me/keys/connect")

      assert has_element?(view, "#harness-profile-scope", "restricts the key")

      assert has_element?(
               view,
               ~s(select[name="harness[model]"][required] option[value=""]),
               "Choose a model"
             )

      refute has_element?(
               view,
               ~s(select[name="harness[model]"] option[value="live-harness-model"][selected])
             )

      refute has_element?(
               view,
               ~s(select[name="harness[model]"] option[value="claude-client-login-only"])
             )
    end

    test "gateway authentication explains the supported no-auth backend without changing scope",
         %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/me/keys/connect")

      assert has_element?(
               view,
               ~s(select[name="harness[login]"] option[value="gateway"]),
               "credential or no authentication"
             )

      assert has_element?(
               view,
               ~s(select[name="harness[model]"] option[value="live-harness-model"])
             )

      refute has_element?(
               view,
               ~s(select[name="harness[model]"] option[value="claude-client-login-only"])
             )
    end

    test "cannot mint a key for a model needing the client's separate login", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/me/keys/connect")

      html =
        render_submit(view, "connect", %{
          "harness" => %{
            "name" => "client-login",
            "project_id" => Project.default_id(),
            "dialect" => "anthropic",
            "model" => "claude-client-login-only",
            "base_url" => "https://ixway.example"
          }
        })

      assert html =~ "Could not connect harness"
      refute Repo.exists?(from k in Key, where: k.name == "client-login-model")
    end

    test "names the backends it cannot offer, and why, even when models are offered", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/me/keys/connect")

      assert has_element?(view, "details#connect-skipped-backends")
      assert has_element?(view, "#connect-skipped-client-login-only", "its own login")
      refute has_element?(view, "#connect-submit[disabled]")

      # The ways on name the Settings areas that hold them, not Fleet.
      assert has_element?(
               view,
               ~s(#connect-backends[href="/configure/providers"]),
               "Providers & Models"
             )

      refute has_element?(view, "#connect-fleet")

      assert has_element?(
               view,
               ~s(#connect-settings-mint[href="/configure/access?tab=credentials"]),
               "Settings"
             )

      refute has_element?(view, "#connect-settings-mint", "Configure")
    end

    test "points key and profile changes at the area that holds keys", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/me/keys/connect")

      assert has_element?(
               view,
               ~s(#harness-profile-scope a[href="/configure/access?tab=credentials"]),
               "Settings › Access › Credentials"
             )

      refute has_element?(view, "#harness-profile-scope", "Access & people")

      view |> form("#connect-harness-form", harness: %{login: "client"}) |> render_change()

      assert has_element?(
               view,
               ~s(#connect-client-settings-link[href="/configure/access?tab=credentials"]),
               "Settings › Access › Credentials"
             )
    end

    test "with no backend that takes the harness's login, points at the backend editor", %{
      conn: conn
    } do
      Application.put_env(:ixway, Ixway.Gateway,
        backends: [
          %{
            id: "harness-live-test",
            dialect: :anthropic,
            engine: :ollama,
            base_url: "http://127.0.0.1:11434",
            auth: :none,
            models: ["live-harness-model"],
            priority: 10
          }
        ],
        aliases: [],
        intents: [],
        baseline: nil
      )

      :ok = Registry.reload()
      {:ok, view, _html} = live(conn, ~p"/me/keys/connect")
      view |> form("#connect-harness-form", harness: %{login: "client"}) |> render_change()

      assert has_element?(
               view,
               ~s(#connect-login-backends[href="/configure/providers"]),
               "Providers & Models"
             )
    end

    test "with no backend at all, opens the Add backend editor", %{conn: conn} do
      Application.put_env(:ixway, Ixway.Gateway,
        backends: [],
        aliases: [],
        intents: [],
        baseline: nil
      )

      :ok = Registry.reload()
      {:ok, view, _html} = live(conn, ~p"/me/keys/connect")

      assert has_element?(
               view,
               ~s(#connect-skipped-backends #connect-add-backend[href="/configure/providers?new=provider&tab=cloud"])
             )

      refute has_element?(view, "#connect-skipped-backends", "Fleet")
    end

    test "mints a one-time pair and removes both secrets when dismissed", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/me/keys/connect")

      html =
        view
        |> form("#connect-harness-form",
          harness: %{
            name: "conductor",
            project_id: Project.default_id(),
            dialect: "anthropic",
            model: "live-harness-model",
            base_url: "https://ixway.example"
          }
        )
        |> render_submit()

      assert [model_token] = Regex.run(~r/ixk_[A-Za-z0-9_-]+/, html)
      assert [telemetry_token] = Regex.run(~r/ixt_[A-Za-z0-9_-]+/, html)
      assert has_element?(view, "#harness-bundle[phx-hook=CredentialReceipt][role=region]")
      assert has_element?(view, "#harness-bundle-title[tabindex='-1']", "conductor is ready")
      refute has_element?(view, "#connect-harness-form")
      refute has_element?(view, "#connect-submit")

      assert has_element?(
               view,
               "#harness-model-configuration",
               "ANTHROPIC_BASE_URL='https://ixway.example'"
             )

      assert has_element?(
               view,
               "#harness-telemetry-configuration",
               "Claude Code telemetry (~/.claude/settings.json)"
             )

      assert has_element?(
               view,
               "#harness-telemetry-configuration-note",
               "Claude Code ignores these variables in a repository's .claude/settings.json."
             )

      assert has_element?(
               view,
               "#harness-telemetry-configuration-block-value",
               ~s("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT": "https://ixway.example/v1/traces")
             )

      assert has_element?(
               view,
               "#harness-telemetry-configuration-block-value",
               ~s("CLAUDE_CODE_ENABLE_TELEMETRY": "1")
             )

      refute has_element?(view, "#harness-telemetry-configuration", "IXWAY_TELEMETRY_KEY")

      # Every show-once secret and configuration block carries a copy control
      # pointed at the text it copies.
      for block <- ~w(harness-model-token-block harness-telemetry-token-block
                      harness-model-configuration-block harness-telemetry-configuration-block) do
        assert has_element?(
                 view,
                 ~s(##{block}-copy[phx-hook][data-copy-target="#{block}-value"])
               )
      end

      assert has_element?(view, "#harness-model-token-block-value", model_token)

      model_key = Repo.get_by!(Key, name: "conductor-model")

      telemetry =
        Repo.get_by!(Credential,
          project_id: Project.default_id(),
          name: "conductor-telemetry"
        )

      assert model_key.key_hash == Keys.hash_token(model_token)
      assert telemetry.token_hash == Keys.hash_token(telemetry_token)

      dismissed = view |> element("#dismiss-harness-bundle") |> render_click()
      refute dismissed =~ model_token
      refute dismissed =~ telemetry_token
      refute has_element?(view, "#harness-bundle")
      assert has_element?(view, "#connect-harness-form")
    end

    test "queued submits cannot replace an undisclosed receipt or create another pair", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/me/keys/connect")

      attrs = %{
        "name" => "keep-receipt",
        "project_id" => Project.default_id(),
        "dialect" => "anthropic",
        "model" => "live-harness-model",
        "base_url" => "https://ixway.example"
      }

      html = render_submit(view, "connect", %{"harness" => attrs})
      [token] = Regex.run(~r/ixk_[A-Za-z0-9_-]+/, html)
      [telemetry_token] = Regex.run(~r/ixt_[A-Za-z0-9_-]+/, html)
      before = Repo.aggregate(Key, :count)
      before_telemetry = Repo.aggregate(Credential, :count)

      for params <- [attrs, Map.put(attrs, "name", "queued-new-name")] do
        render_submit(view, "connect", %{"harness" => params})
        assert has_element?(view, "#harness-model-token-block-value", token)
        assert has_element?(view, "#harness-telemetry-token-block-value", telemetry_token)
        assert Repo.aggregate(Key, :count) == before
        assert Repo.aggregate(Credential, :count) == before_telemetry
      end

      view |> element("#dismiss-harness-bundle") |> render_click()
      render_submit(view, "connect", %{"harness" => Map.put(attrs, "name", "after-done")})
      assert has_element?(view, "#harness-bundle-title", "after-done is ready")
      refute has_element?(view, "#harness-model-token-block-value", token)
    end

    test "changes dialect without minting and renders the current model catalogue", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/me/keys/connect")

      html =
        render_change(view, "validate", %{
          "harness" => %{
            "name" => "codex",
            "project_id" => Project.default_id(),
            "dialect" => "responses",
            "model" => "live-harness-model",
            "base_url" => "https://ixway.example"
          }
        })

      assert html =~ "OpenAI Responses / Codex"
      assert html =~ "live-harness-model"
      refute Repo.exists?(from k in Key, where: k.name == "codex-model")
    end

    test "reports a duplicate atomically", %{conn: conn} do
      {:ok, _credential, _token} =
        Ixway.Execution.create_credential(Project.default_id(), %{name: "duplicate-telemetry"})

      {:ok, view, _html} = live(conn, ~p"/me/keys/connect")

      html =
        view
        |> form("#connect-harness-form",
          harness: %{
            name: "duplicate",
            project_id: Project.default_id(),
            dialect: "openai_chat",
            model: "live-harness-model",
            base_url: "https://ixway.example"
          }
        )
        |> render_submit()

      assert html =~ "Could not mint telemetry credential"
      refute Repo.exists?(from k in Key, where: k.name == "duplicate-model")
      refute has_element?(view, "#harness-bundle")
    end
  end

  describe "an install whose only backends take the harness's own login" do
    setup :register_and_log_in_user

    setup do
      Application.put_env(:ixway, Ixway.Gateway,
        backends: [
          %{
            id: "subscription-anthropic",
            dialect: :anthropic,
            base_url: "https://api.anthropic.com",
            auth: :client_passthrough,
            models: ["claude-subscription-only"],
            priority: 10
          },
          %{
            id: "subscription-codex",
            dialect: :responses,
            base_url: "https://chatgpt.com/backend-api/codex",
            auth: :client_passthrough,
            models: ["gpt-subscription-only"],
            priority: 20
          }
        ],
        aliases: [],
        intents: [],
        baseline: nil
      )

      :ok = Registry.reload()
    end

    test "never shows the disabled button without naming the skipped backends and a way on",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/me/keys/connect")

      assert has_element?(view, "#connect-submit[disabled]")
      assert has_element?(view, "#connect-skipped-backends[role=status]")

      for backend <- ~w(subscription-anthropic subscription-codex) do
        assert has_element?(view, "#connect-skipped-#{backend}", "its own login")
      end

      assert has_element?(
               view,
               ~s(#connect-settings-mint[href="/configure/access?tab=credentials"])
             )

      assert has_element?(view, "#connect-use-client-login")
    end

    test "the harness's own login mints a plain key and the bring-your-own-login recipe",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/me/keys/connect")

      view |> element("#connect-use-client-login") |> render_click()

      refute has_element?(view, "#connect-submit[disabled]")
      refute has_element?(view, ~s(select[name="harness[model]"]))
      assert has_element?(view, "#connect-login-help", "subscription-anthropic")

      html =
        view
        |> form("#connect-harness-form",
          harness: %{name: "own-login", base_url: "https://ixway.example"}
        )
        |> render_submit()

      assert [token] = Regex.run(~r/ixk_[A-Za-z0-9_-]+/, html)
      key = Repo.get_by!(Key, name: "own-login-model")
      assert key.key_hash == Keys.hash_token(token)
      assert key.allowed_intents == nil
      assert key.default_intent == nil

      configuration = "#harness-model-configuration"
      assert has_element?(view, configuration, "Claude Code, with its own login")
      assert has_element?(view, configuration, "export IXWAY_API_KEY='#{token}'")

      assert has_element?(
               view,
               configuration,
               ~s(ANTHROPIC_CUSTOM_HEADERS="x-ixway-key: $IXWAY_API_KEY")
             )

      assert has_element?(view, configuration, "unset ANTHROPIC_API_KEY")
      refute has_element?(view, configuration, "ANTHROPIC_MODEL")
    end
  end
end
