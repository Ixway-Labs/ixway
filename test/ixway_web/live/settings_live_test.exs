defmodule IxwayWeb.SettingsLiveTest do
  @moduledoc """
  The settings write-half.

  This is the one screen that issues a credential, so the tests defend two
  things that are easy to get wrong and expensive to get wrong quietly.

  **The token is shown once and is not recoverable.** Only its SHA-256 reaches
  the database. A test that merely asserted "a key was created" would pass
  against an implementation that stored the plaintext.

  **Revocation is a status change, not a delete.** The ledger references the
  key, and spend history that vanished when a key was retired would be worse
  than no history at all.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import IxwayWeb.ConfigureReview

  alias Ixway.Admin
  alias Ixway.Codex.Account, as: CodexAccount
  alias Ixway.Codex.Accounts, as: CodexAccounts
  alias Ixway.Gateway.{Key, Keys, Registry}
  alias Ixway.Observe.{Outputs, RequestRecord}
  alias Ixway.Org
  alias Ixway.Pricing.{PriceRow, Table}
  alias Ixway.Repo
  alias Ixway.Shape
  alias IxwayWeb.GridHelpers

  @codex_account "00000000-0000-4000-8000-00000000c0de"

  setup :register_and_log_in_owner

  defp owner(conn),
    do: log_in_user(conn, Ixway.AccountsFixtures.user_fixture(%{role: "owner"}))

  describe "what capture-off costs, stated for the configuration in force" do
    setup do
      original = Application.get_env(:ixway, Ixway.Observe.Extract)

      on_exit(fn ->
        if original,
          do: Application.put_env(:ixway, Ixway.Observe.Extract, original),
          else: Application.delete_env(:ixway, Ixway.Observe.Extract)
      end)

      :ok
    end

    test "with the ephemeral tier off, capture-off means no insight at all", %{conn: conn} do
      Application.put_env(:ixway, Ixway.Observe.Extract, ephemeral: false)

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials&new=key")

      assert has_element?(view, "#capture-off-no-insight")
      refute has_element?(view, "#capture-off-ephemeral")

      # The remedy is a link to the setting's own row, not a dotted key or a
      # citation, and the row it names exists.
      refute has_element?(view, "#capture-off-no-insight", "ADR-")
      refute has_element?(view, "#capture-off-no-insight", "accrete")

      assert has_element?(
               view,
               ~s(#capture-off-ephemeral-setting[href$="#setting-extract-ephemeral"])
             )

      {:ok, insights, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")
      assert has_element?(insights, "#setting-extract-ephemeral")
      {:ok, privacy, _html} = live(owner(conn), ~p"/configure/data")
      assert has_element?(privacy, "#setting-retention-raw_capture_days")
      assert has_element?(privacy, "#setting-retention-forget_content_days")
    end

    test "with the tier on, it says what capture-off actually still costs", %{conn: conn} do
      # The reason this is read live rather than hardcoded: the sentence that
      # was true before the ephemeral tier existed is false once it is on, and
      # a page asserting the old one would send an operator looking for a
      # defect that is not there.
      Application.put_env(:ixway, Ixway.Observe.Extract, ephemeral: true)

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials&new=key")

      assert has_element?(view, "#capture-off-ephemeral")
      refute has_element?(view, "#capture-off-no-insight")
      assert has_element?(view, "#capture-off-ephemeral", "readable request bodies")
      refute has_element?(view, "#capture-off-ephemeral", "ADR-")
      refute has_element?(view, "#capture-off-ephemeral", "accrete")
    end
  end

  describe "minting a virtual key" do
    test "shows the token exactly once and stores only its hash", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials&new=key")

      html =
        view
        |> form("#mint-key-form",
          key: %{name: "minted-here", scope: "unrestricted", budget_usd: "", budget_window: ""}
        )
        |> render_submit()

      assert html =~ "minted-here"
      assert [token] = Regex.run(~r/ixk_[A-Za-z0-9_\-]+/, html)

      key = Repo.get_by!(Key, name: "minted-here")

      # The plaintext is nowhere in the database — only a hash of it.
      assert key.key_hash == Keys.hash_token(token)
      refute to_string(key.key_hash) == token

      # And it authenticates, so the one copy the operator saw is the real one.
      assert {:ok, authenticated} = Keys.authenticate(token)
      assert authenticated.name == "minted-here"

      # Dismissing removes the only copy from the page. There is no recovery
      # path, which is the design rather than an omission.
      refute view |> element("button", "Done") |> render_click() =~ token
    end

    test "stores bodies by default, and privacy mode warns before the key exists (ADR-0280)",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials&new=key")

      assert has_element?(view, "#mint-key-form input[name='key[raw_capture]'][checked]")
      assert has_element?(view, "#mint-privacy-mode:not([checked])")
      # Written into the form, hidden until the box is ticked.
      assert has_element?(view, "#mint-privacy-warning.hidden", "Lower insight quality")

      view
      |> form("#mint-key-form",
        key: %{name: "private-key", scope: "unrestricted", privacy_mode: "true"}
      )
      |> render_submit()

      key = Repo.get_by!(Key, name: "private-key")
      assert key.privacy_mode
      assert Key.private?(key)
      assert has_element?(view, "#settings-keys .masu-row span.badge-warning", "private")
    end

    test "a budget is attached when both amount and window are given", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials&new=key")

      view
      |> form("#mint-key-form",
        key: %{
          name: "budgeted",
          scope: "unrestricted",
          budget_usd: "25.00",
          budget_window: "monthly"
        }
      )
      |> render_submit()

      key = Repo.get_by!(Key, name: "budgeted")

      assert Decimal.equal?(key.budget_usd, Decimal.new("25.00"))
      assert key.budget_window == "monthly"
    end

    test "a duplicate name is rejected with a reason rather than crashing", %{conn: conn} do
      {:ok, _key, _token} = Keys.create_key(%{name: "taken"})

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials&new=key")

      html =
        view
        |> form("#mint-key-form", key: %{name: "taken", scope: "unrestricted"})
        |> render_submit()

      assert html =~ "Key not created"
      assert has_element?(view, "#mint-key-form", "has already been taken")
      assert Repo.aggregate(from(k in Key, where: k.name == "taken"), :count) == 1
    end

    test "a budget typed with the window left at No budget is refused beside the window", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials&new=key")

      view
      |> form("#mint-key-form",
        key: %{
          name: "meant-capped",
          scope: "unrestricted",
          budget_usd: "25.00",
          budget_window: ""
        }
      )
      |> render_submit()

      # The refusal sits under the Window select, the key does not exist, and
      # nothing claims it was created.
      assert has_element?(
               view,
               "#mint-key-form select[name='key[budget_window]'].select-error"
             )

      assert has_element?(view, "#mint-key-form", "choose a window for this budget")
      refute has_element?(view, "#minted-token")
      refute Repo.exists?(from k in Key, where: k.name == "meant-capped")

      # What was typed survives, so fixing the window is one change.
      assert has_element?(view, ~s(#mint-key-form input[name="key[budget_usd]"][value="25.00"]))
    end

    test "a weekly budget can be minted, and the result says the key is capped", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials&new=key")

      view
      |> form("#mint-key-form",
        key: %{name: "weekly", scope: "unrestricted", budget_usd: "10", budget_window: "weekly"}
      )
      |> render_submit()

      key = Repo.get_by!(Key, name: "weekly")
      assert key.budget_window == "weekly"
      assert has_element?(view, "#minted-token-budget", "$10.00 per week")
    end

    test "the minted key has a copy control and a configuration block to paste", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials&new=key")

      html =
        view
        |> form("#mint-key-form", key: %{name: "pasteable", scope: "unrestricted"})
        |> render_submit()

      assert [token] = Regex.run(~r/ixk_[A-Za-z0-9_\-]+/, html)

      assert has_element?(
               view,
               ~s(#minted-token-secret-copy[phx-hook][data-copy-target="minted-token-secret-value"])
             )

      assert has_element?(view, "#minted-token-secret-value", token)
      assert has_element?(view, "#minted-token-budget", "uncapped")

      # Claude Code first, with the base URL and the key's variable in its header.
      assert has_element?(view, "#minted-configuration-value", "ANTHROPIC_BASE_URL=")
      assert has_element?(view, "#minted-configuration-value", "export IXWAY_API_KEY='#{token}'")

      assert has_element?(
               view,
               "#minted-configuration-value",
               ~s(ANTHROPIC_CUSTOM_HEADERS="x-ixway-key: $IXWAY_API_KEY")
             )

      assert has_element?(view, "#minted-configuration-copy[phx-hook]")

      # Every tab reads the key from the same variable.
      view |> element("#minted-dialect-openai_chat") |> render_click()
      assert has_element?(view, "#minted-configuration-value", "export IXWAY_API_KEY='#{token}'")

      view |> element("#minted-dialect-responses") |> render_click()
      assert has_element?(view, "#minted-configuration-value", ~s(env_key = "IXWAY_API_KEY"))

      view |> element("#minted-login-toggle") |> render_click()
      assert has_element?(view, "#minted-configuration-value", "requires_openai_auth = true")
    end
  end

  describe "minting on an install with no routing profiles" do
    setup do
      original = Application.get_env(:ixway, Ixway.Gateway)
      Application.put_env(:ixway, Ixway.Gateway, Keyword.put(original, :intents, []))
      :ok = Registry.reload()

      on_exit(fn ->
        Application.put_env(:ixway, Ixway.Gateway, original)
        Registry.reload()
      end)
    end

    test "defaults to every configured model, says why, and mints on the first try", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials&new=key")

      assert has_element?(view, "#mint-scope-note", "No routing profiles exist yet")

      assert has_element?(
               view,
               ~s(#mint-key-form select[name="key[scope]"] option[value="unrestricted"][selected])
             )

      refute has_element?(
               view,
               ~s(#mint-key-form select[name="key[scope]"] option[value="profiles"])
             )

      # Nothing but a name: the defaults the form renders are what submits.
      view |> form("#mint-key-form", key: %{name: "first-key"}) |> render_submit()

      assert has_element?(view, "#minted-token")
      assert Repo.get_by!(Key, name: "first-key").allowed_intents == nil
    end
  end

  describe "a budgeted key in the keys table" do
    test "shows spent and remaining this window, linked to the Spend burn-down", %{conn: conn} do
      {:ok, budgeted, _token} =
        Keys.create_key(%{name: "capped", budget_usd: "20", budget_window: "monthly"})

      {:ok, plain, _token} = Keys.create_key(%{name: "uncapped"})

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")

      link = "#key-#{budgeted.id}-burndown"
      assert has_element?(view, ~s(#{link} a[href="/spend#spend-burndown"]))
      assert has_element?(view, link, "$0.00")
      assert has_element?(view, link, "$20.00")
      assert has_element?(view, ".masu-row:has(#key-#{budgeted.id})", "Monthly")
      refute has_element?(view, "#key-#{plain.id}-burndown")
    end
  end

  describe "revoking" do
    test "flips status and keeps the row, because the ledger references it", %{conn: conn} do
      {:ok, key, _token} = Keys.create_key(%{name: "doomed"})

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")

      view |> element("#key-#{key.id}-menu-revoke") |> render_click()

      reloaded = Repo.get!(Key, key.id)
      assert reloaded.status == "revoked"

      # Deleting would orphan every request that spent through it.
      assert Repo.aggregate(from(k in Key, where: k.id == ^key.id), :count) == 1
    end

    test "a revoked key no longer authenticates", %{conn: conn} do
      {:ok, key, token} = Keys.create_key(%{name: "cut-off"})
      assert {:ok, _key} = Keys.authenticate(token)

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")
      view |> element("#key-#{key.id}-menu-revoke") |> render_click()

      assert Keys.authenticate(token) == :error
    end
  end

  describe "pricing overrides" do
    test "adding a row writes it and reloads the live table", %{conn: conn} do
      exact = :ets.tab2list(:ixway_pricing_exact)
      wildcards = :persistent_term.get({Table, :wildcards}, %{})

      # SQL sandbox rollback does not undo the live pricing snapshot. Restore
      # both tiers so this wildcard cannot affect another test's settlement.
      on_exit(fn ->
        :ets.delete_all_objects(:ixway_pricing_exact)
        :ets.insert(:ixway_pricing_exact, exact)
        :persistent_term.put({Table, :wildcards}, wildcards)
      end)

      {:ok, view, _html} = live(conn, ~p"/configure/pricing?tab=prices")
      view |> element("#override-add") |> render_click()

      view
      |> form("#add-price-form",
        price: %{
          pattern: "test-model-*",
          usage_type: "input",
          usd_per_million: "4.20",
          provenance: "override",
          source_ref: "ticket-91",
          backend_id: ""
        }
      )
      |> render_submit()

      # Staged, then saved from the review bar.
      refute Repo.get_by(PriceRow, pattern: "test-model-*")
      save_review(view)

      row = Repo.get_by!(PriceRow, pattern: "test-model-*")
      assert has_element?(view, "#override-#{row.id}")

      assert row.provenance == "override"
      assert row.usage_type == "input"
      assert row.backend_id == nil
      # A hand-entered rate has to name where it came from.
      assert row.source_ref == "ticket-91"

      # Effective-dated rather than edited in place, so a historical
      # request stays reproducible against the price it was actually charged.
      assert row.effective_from
      assert is_nil(row.effective_to)
    end

    test "an invalid row reports why instead of failing silently", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/pricing?tab=prices")
      view |> element("#override-add") |> render_click()

      view
      |> form("#add-price-form",
        price: %{
          pattern: "bad",
          usage_type: "input",
          usd_per_million: "not-a-number",
          provenance: "override"
        }
      )
      |> render_submit()

      assert has_element?(view, "#override-error", "usd_per_million is invalid")
      refute has_element?(view, "#review-bar")
      refute Repo.exists?(from p in PriceRow, where: p.pattern == "bad")
    end
  end

  describe "live key updates" do
    # `Ixway.Gateway.Keys` broadcasts every mutation for cache coherence; the
    # page rides the same topic. The interesting property is not that a
    # broadcast refreshes the list — it is that doing so cannot destroy the
    # one-time token, which is the only unrecoverable thing on this screen.

    test "a key minted elsewhere appears without a reload", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")

      refute has_element?(view, "#settings-keys .masu-body .masu-row", "minted-elsewhere")

      # Another LiveView, another operator, or another node: the mutation and
      # its broadcast happen entirely outside this socket.
      {:ok, key, _token} = Keys.create_key(%{name: "minted-elsewhere"})
      _flushed = :sys.get_state(view.pid)

      assert has_element?(view, "#settings-keys .masu-body .masu-row", "minted-elsewhere")
      assert has_element?(view, "#key-#{key.id}-menu-revoke")
    end

    test "a key revoked elsewhere loses its revoke button without a reload", %{conn: conn} do
      {:ok, key, _token} = Keys.create_key(%{name: "revoked-elsewhere"})

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")
      assert has_element?(view, "#key-#{key.id}-menu-revoke")

      {:ok, _key} = Keys.revoke_key("revoked-elsewhere")
      _flushed = :sys.get_state(view.pid)

      # Automatic archival removes clutter, not the identity behind history.
      refute has_element?(view, "#key-#{key.id}")
      view |> form("#key-status-filter", key_filter: %{status: ["revoked"]}) |> render_change()
      assert_patch(view, "/configure/access?keys=revoked&tab=credentials")
      assert has_element?(view, "#settings-keys .masu-body .masu-row", "revoked-elsewhere")
      refute has_element?(view, "#key-#{key.id}-menu-revoke")
    end

    test "a broadcast does not wipe a token that is still on screen", %{conn: conn} do
      # The token is displayed exactly once and is not recoverable. Nothing in
      # today's refresh path clears `:minted`, and this pins it there: a
      # credential destroyed mid-copy by an unrelated operator's key mint is
      # the kind of bug that is only ever found by the person who lost it.
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials&new=key")

      html =
        view
        |> form("#mint-key-form",
          key: %{name: "mine", scope: "unrestricted", budget_usd: "", budget_window: ""}
        )
        |> render_submit()

      assert [token] = Regex.run(~r/ixk_[A-Za-z0-9_\-]+/, html)

      # Somebody else mints a key while the token is still being read.
      {:ok, _other, _other_token} = Keys.create_key(%{name: "theirs"})
      _flushed = :sys.get_state(view.pid)

      after_broadcast = render(view)

      assert after_broadcast =~ token, "the one-time token was wiped by an unrelated broadcast"
      assert has_element?(view, "#minted-token")
      assert has_element?(view, "#settings-keys .masu-body .masu-row", "theirs")
    end
  end

  describe "the effective gateway topology" do
    test "keeps only bootstrap infrastructure outside the control plane", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/configure/instance?tab=topology")

      assert html =~ "Deployment-owned prerequisites"
      assert html =~ "gateway.topology"
      refute html =~ "Counterfactual baseline"
    end

    test "renders provider-native backends without inventing a URL or exposing credentials", %{
      conn: conn
    } do
      original = Application.get_env(:ixway, Ixway.Gateway)

      Application.put_env(:ixway, Ixway.Gateway,
        backends: [
          %{
            id: "google-native",
            provider: :google,
            auth: :provider,
            models: ["gemini-2.5-flash"]
          }
        ],
        aliases: [],
        baseline: nil
      )

      Ixway.Gateway.Registry.reload()

      on_exit(fn ->
        Application.put_env(:ixway, Ixway.Gateway, original)
        Ixway.Gateway.Registry.reload()
      end)

      {:ok, view, html} = live(conn, ~p"/configure/providers?tab=cloud")

      assert html =~ "google-native"
      assert html =~ "Provider default"
      assert has_element?(view, "#connection-google-native", "cloud identity")
      assert has_element?(view, "#connection-google-native", "google")

      {:ok, fleet, _html} = live(conn, ~p"/fleet")
      assert has_element?(fleet, "#backend-google-native")
    end

    test "prominently renders empty-catalogue remediation and the effective count", %{
      conn: conn
    } do
      original = Application.get_env(:ixway, Ixway.Gateway)

      Application.put_env(:ixway, Ixway.Gateway,
        backends: [
          %{
            id: "undeclared-passthrough",
            dialect: :anthropic,
            base_url: "https://api.anthropic.com",
            auth: :client_passthrough,
            models: []
          }
        ],
        aliases: [],
        intents: [],
        catalog_defaults: %{},
        baseline: nil
      )

      Ixway.Gateway.Registry.reload()

      on_exit(fn ->
        Application.put_env(:ixway, Ixway.Gateway, original)
        Ixway.Gateway.Registry.reload()
      end)

      {:ok, view, html} = live(conn, ~p"/configure/providers?tab=cloud")

      assert has_element?(view, "#topology-catalogue-status.alert-warning")
      assert html =~ "0 discoverable models"
      assert html =~ "empty_model_catalogue"
      assert html =~ "backend_serves_no_models"
      assert html =~ "undeclared-passthrough"
      assert html =~ "catalog_defaults"
      assert has_element?(view, "#catalogue-notices", "Add explicit model IDs")
    end

    test "a declared baseline renders its contract terms", %{conn: conn} do
      # Every other test on this page configures `baseline: nil`, so the
      # baseline-present branch was never rendered by anything — which is how
      # a `Protocol.UndefinedError` from enumerating the struct reached a
      # browser. Asserting on the section heading alone could not catch it.
      original = Application.get_env(:ixway, Ixway.Gateway)

      Application.put_env(:ixway, Ixway.Gateway,
        backends: [],
        aliases: [],
        baseline: %{
          model: "claude-sonnet-5",
          effective_from: ~U[2026-08-02 00:00:00Z],
          ref: "MSA-2026-014",
          monthly_cap_usd: Decimal.new("25000"),
          monthly_cap_tokens: 1_000_000_000
        }
      )

      Ixway.Gateway.Registry.reload()

      on_exit(fn ->
        Application.put_env(:ixway, Ixway.Gateway, original)
        Ixway.Gateway.Registry.reload()
      end)

      {:ok, _view, html} = live(conn, ~p"/configure/pricing?tab=baseline")

      assert html =~ "claude-sonnet-5"
      assert html =~ "2026-08-02"
      assert html =~ "MSA-2026-014"

      # The cap terms are the point of carrying them: a reader must be able
      # to see the bound, and see when there isn&#39;t one.
      assert html =~ "25,000"
      assert html =~ "1,000,000,000"
    end

    test "an undeclared cap reads as uncapped rather than as absent", %{conn: conn} do
      original = Application.get_env(:ixway, Ixway.Gateway)

      Application.put_env(:ixway, Ixway.Gateway,
        backends: [],
        aliases: [],
        baseline: %{model: "claude-sonnet-5", effective_from: ~U[2026-08-02 00:00:00Z]}
      )

      Ixway.Gateway.Registry.reload()

      on_exit(fn ->
        Application.put_env(:ixway, Ixway.Gateway, original)
        Ixway.Gateway.Registry.reload()
      end)

      {:ok, _view, html} = live(conn, ~p"/configure/pricing?tab=baseline")

      # Pricing › Baseline's In force card says "no cap".
      assert html =~ "no cap"
      assert html =~ "open-ended"
    end

    test "credentials are never rendered, only their mode", %{conn: conn} do
      original = Application.get_env(:ixway, Ixway.Gateway)

      Application.put_env(:ixway, Ixway.Gateway,
        backends: [
          %{
            id: "secretive",
            dialect: :anthropic,
            engine: :cloud,
            base_url: "http://localhost:1",
            auth: {:api_key, "sk-super-secret-value"},
            models: ["m"],
            priority: 10
          }
        ],
        aliases: [],
        baseline: nil
      )

      Ixway.Gateway.Registry.reload()

      on_exit(fn ->
        Application.put_env(:ixway, Ixway.Gateway, original)
        Ixway.Gateway.Registry.reload()
      end)

      {:ok, _view, html} = live(conn, ~p"/configure/providers?tab=cloud")

      assert html =~ "API key in a config file"
      refute html =~ "sk-super-secret-value"
    end
  end

  describe "people & teams" do
    alias Ixway.Operator.Settings

    test "the enterprise posture button moves the two settings and says so", %{conn: conn} do
      {:ok, view, _html} = live(owner(conn), ~p"/configure/data")

      view |> element("#enterprise-posture") |> render_click()

      assert Settings.value!("insights.min_group_size") == 10
      assert Settings.value!("insights.individual_narratives") == false
      assert has_element?(view, "#setting-insights-min_group_size .ix-tag.is-changed", "changed")

      view
      |> form("#setting-insights-individual_narratives",
        setting: %{key: "insights.individual_narratives", value: "true"}
      )
      |> render_submit()

      save_review(view)

      assert Settings.value!("insights.individual_narratives") == true

      assert has_element?(view, ~s(#value-insights-individual_narratives[checked]))

      {:ok, _} = Settings.reset("insights.min_group_size", nil, "test")
      {:ok, _} = Settings.reset("insights.individual_narratives", nil, "test")
    end
  end

  # ADR-0064 §2.10: a key row opens the ledger by key and Workforce at
  # the key's own principal; a price row opens the ledger
  # by the models its pattern names, where the pattern has a spelling; a
  # shaping family row opens its line on the savings statement.
  describe "admin rows drill" do
    test "a key opens its requests and its principal", %{conn: conn} do
      {:ok, mine, _token} = Admin.create_key(%{name: "drill-mine"})
      {:ok, theirs, _token} = Admin.create_key(%{name: "drill-theirs"})
      request!(mine, "drill-mine-session")
      request!(theirs, "drill-theirs-session")

      {:principal, principal_id} = Org.resolve(%{key_id: mine.id}, Org.mapping())

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")

      assert has_element?(
               view,
               ~s(#key-#{mine.id}-menu-requests[href="/requests?key=drill-mine&via=settings"])
             )

      assert has_element?(
               view,
               ~s(#key-#{mine.id}-menu-workforce[href="/workforce?principal=#{principal_id}&via=settings"])
             )

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#key-#{mine.id}-menu-requests") |> render_click()

      {:ok, requests, _html} = live(conn, to)
      assert has_element?(requests, "#filter-chip-key-drill-mine", "Key: drill-mine")
      assert has_element?(requests, ~s(#requests-table [title="drill-mine-session"]))
      refute has_element?(requests, ~s(#requests-table [title="drill-theirs-session"]))
    end

    test "a price row's ⋯ menu opens the ledger by the models its pattern names", %{
      conn: conn
    } do
      exact = price_row!("drill-exact-model", nil)
      glob = price_row!("drill-glob-*", "drill-backend")
      inert = price_row!("drill-*-mid", nil)

      {:ok, view, _html} = live(conn, ~p"/configure/pricing?tab=prices")

      assert has_element?(
               view,
               ~s(#override-#{exact.id}-requests[href="/requests?model=drill-exact-model&via=settings"])
             )

      assert has_element?(
               view,
               ~s(#override-#{glob.id}-requests[href="/requests?backend=drill-backend&model=drill-glob-%2A&via=settings"])
             )

      assert has_element?(view, "#override-#{inert.id}", "drill-*-mid")
      refute has_element?(view, "#override-#{inert.id}-requests")

      {:ok, requests, _html} = live(conn, "/requests?model=drill-glob-*&via=settings")
      assert has_element?(requests, "#filter-chip-model-drill-glob-", "Model: drill-glob-…")
    end

    test "a shaping family opens its line on the savings statement", %{conn: conn} do
      [name | _rest] = Shape.family_names()

      {:ok, view, _html} = live(conn, ~p"/configure/optimization")

      assert has_element?(
               view,
               ~s(#family-#{name}-savings[href="/savings?family=#{name}&via=settings#shaping-family-#{name}"])
             )
    end
  end

  describe "key inventory and credential guidance" do
    test "archival preserves identities for history that arrives after revocation", %{conn: conn} do
      {:ok, key, token} = Keys.create_key(%{name: "late-history"})
      {:ok, _revoked} = Keys.revoke_key(key.name)
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials&keys=revoked")
      assert has_element?(view, "#key-#{key.id}-history", "No recorded activity yet")
      refute match?({:ok, _key}, Keys.authenticate(token))

      request = request!(key, "after-revocation")
      assert Repo.get!(RequestRecord, request.id).virtual_key_id == key.id
      view |> form("#key-status-filter", key_filter: %{status: [""]}) |> render_change()

      # The same rows, so the grid keeps its element and sends its cells as data.
      assert [%{"name" => name}] = GridHelpers.page_rows(view, "settings-keys")
      assert name =~ "History retained"
      assert Repo.get!(Key, key.id).status == "revoked"
    end

    test "active is the default, and a row's menu holds Edit and Revoke", %{conn: conn} do
      {:ok, active, _token} = Keys.create_key(%{name: "current-key"})
      {:ok, archived, _token} = Keys.create_key(%{name: "old-key"})
      {:ok, _revoked} = Keys.revoke_key(archived.name)
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")
      assert has_element?(view, "#key-#{active.id}")
      refute has_element?(view, "#key-#{archived.id}")
      assert has_element?(view, "#key-#{active.id}-menu-items #key-#{active.id}-menu-revoke")
      assert has_element?(view, "#key-#{active.id}-menu-items #key-#{active.id}-menu-edit")
      view |> form("#key-status-filter", key_filter: %{status: [""]}) |> render_change()
      assert has_element?(view, "#key-#{active.id}")
      assert has_element?(view, "#key-#{archived.id}")
    end

    test "guided ChatGPT sign-in keeps file import as an explained fallback", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/providers?new=chatgpt")
      assert has_element?(view, "#codex-device-start", "Connect ChatGPT")
      assert has_element?(view, "#codex-device-login", "manage this login’s renewal")

      assert has_element?(
               view,
               "details#codex-advanced-import:not([open]) > summary#codex-auth-help[title]",
               "Advanced: import a login file"
             )

      assert has_element?(view, "#codex-fresh-login-browser-value", "CODEX_HOME=")

      assert has_element?(
               view,
               "#codex-fresh-login-browser-value",
               ~s(cli_auth_credentials_store="file")
             )

      assert has_element?(view, "#codex-auth-instructions", "usual CLI and IDE login")
      assert has_element?(view, "#codex-advanced-import", "becomes its refresh owner")

      # File import is available in the fallback, without exposing credentials
      # or offering a save until a usable login has arrived.
      assert has_element?(view, "#codex-import-form input[type=file]")
      refute has_element?(view, "#codex-import-form input[type=password]")
      refute has_element?(view, "#codex-import-form textarea")
      refute has_element?(view, "#codex-login-save")
      refute has_element?(view, "#codex-login-preview", "ChatGPT pro plan")
    end

    test "choosing a login file reports the account and plan it carries", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/providers?new=chatgpt")

      html = upload_codex_login(view, codex_login_file())

      # Both facts come out of the token, so the operator never looks them up.
      assert html =~ "ChatGPT pro plan"
      assert html =~ @codex_account
      assert has_element?(view, "#codex-login-preview", "auth.json")

      # And the import becomes available only once a login is in hand.
      assert has_element?(view, "#codex-login-save:not([disabled])", "Connect account")
    end

    test "a login file that cannot be used names the one thing wrong", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/providers?new=chatgpt")

      # An API-key login rather than a ChatGPT one: the shape a `codex login`
      # with an API key leaves behind.
      html =
        upload_codex_login(view, %{"auth_mode" => "apikey", "OPENAI_API_KEY" => "sk-something"})

      assert html =~ "no OAuth access token"
      refute has_element?(view, "#codex-login-save")
      assert CodexAccounts.list() == []
    end

    test "an import needs no hand-written policy JSON", %{conn: conn} do
      {:ok, key, _token} = Keys.create_key(%{name: "codex-harness"})
      {:ok, view, _html} = live(conn, ~p"/configure/providers?new=chatgpt")

      upload_codex_login(view, codex_login_file())

      # The label is prefilled from the token; the operator states the two
      # things only they can know and submits.
      view
      |> form("#codex-import-form",
        codex: %{
          "extra_models" => "gpt-5.6-sol, gpt-5.6-luna",
          "key_ids" => [key.id],
          "ownership_confirmed" => "true"
        }
      )
      |> render_submit()

      assert [account] = CodexAccounts.list()
      assert account.label =~ "ChatGPT pro"
      assert account.policy["models"] == ["gpt-5.6-sol", "gpt-5.6-luna"]
      assert account.policy["key_ids"] == [key.id]

      # Defaults the form never asked for, so that a Pro-plan operator with no
      # cost model still gets a usable policy.
      assert account.policy["foreground_reserve_percent"] == 20
      assert account.policy["scarcity_usd_per_request"] == 0
      assert account.policy["marginal_usd_per_request"] == nil
      assert account.policy["subscription_usd_per_month"] == nil
    end

    test "known model IDs require an explicit choice, with bulk selection available", %{
      conn: conn
    } do
      {:ok, key, _token} = Keys.create_key(%{name: "codex-harness"})
      with_codex_backend()
      {:ok, view, _html} = live(conn, ~p"/configure/providers?new=chatgpt")

      # Nothing is pre-ticked before a login is chosen; the file is what says
      # which account these would apply to.
      refute has_element?(view, "#codex-import-models option[selected]")

      upload_codex_login(view, codex_login_file())

      # Deployment-wide catalogue entries are choices, not proof that this
      # account can serve them. Importing a login authorizes none by default.
      for model <- ~w(gpt-5.5 gpt-5.6-sol gpt-6-astra) do
        assert has_element?(
                 view,
                 ~s(#codex-import-models option[value="#{model}"])
               )
      end

      refute has_element?(view, "#codex-import-models option[selected]")

      view |> element("button[phx-click=codex_models_all]") |> render_click()
      assert has_element?(view, ~s(#codex-import-models option[value="gpt-6-astra"][selected]))

      # Both bulk actions reflect an explicit operator choice.
      view |> element("button[phx-click=codex_models_none]") |> render_click()
      refute has_element?(view, "#codex-import-models option[selected]")

      view |> element("button[phx-click=codex_models_all]") |> render_click()
      assert has_element?(view, ~s(#codex-import-models option[value="gpt-6-astra"][selected]))

      # Keys are checkboxes too — no ctrl-clicking a native multi-select.
      assert has_element?(view, ~s(#codex-import-keys option[value="#{key.id}"]))
      assert has_element?(view, "#codex-import-form [phx-hook=IxwayPicker] select[multiple]")

      view
      |> form("#codex-import-form",
        codex: %{"key_ids" => [key.id], "ownership_confirmed" => "true"}
      )
      |> render_submit()

      assert [account] = CodexAccounts.list()
      assert "gpt-6-astra" in account.policy["models"]
      assert "gpt-5.6-sol" in account.policy["models"]
    end

    test "a newly discovered Codex model appears as an unchecked policy choice", %{conn: conn} do
      {:ok, key, _token} = Keys.create_key(%{name: "codex-discovery"})

      {:ok, account} =
        CodexAccounts.import(%{
          "label" => "Codex discovery",
          "ownership_confirmed" => true,
          "credentials" => codex_login_file(),
          "policy" => %{"models" => ["gpt-5.6-sol"], "key_ids" => [key.id]}
        })

      Repo.get!(CodexAccount, account.id)
      |> Ecto.Changeset.change(
        available_models: ["gpt-5.6-sol", "gpt-6-sol"],
        models_checked_at: System.system_time(:second)
      )
      |> Repo.update!()

      {:ok, view, _html} = live(conn, ~p"/configure/providers?new=chatgpt")

      assert has_element?(view, ~s(#codex-policy-#{account.id}-models option[value="gpt-6-sol"]))

      refute has_element?(
               view,
               ~s(#codex-policy-#{account.id}-models option[value="gpt-6-sol"][selected])
             )

      assert has_element?(
               view,
               ~s(#codex-policy-#{account.id}-models option[value="gpt-5.6-sol"][selected])
             )
    end

    test "a Selected models import without models is refused in plain words", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/providers?new=chatgpt")
      upload_codex_login(view, codex_login_file())

      html =
        view
        |> form("#codex-import-form",
          codex: %{
            "model_selection" => "selected",
            "extra_models" => "",
            "ownership_confirmed" => "true"
          }
        )
        |> render_submit()

      assert html =~ "the policy needs at least one exact model ID."
      refute html =~ "and one key"
      assert CodexAccounts.list() == []
    end

    # An empty allowlist is still an allowlist: the account connects, and no
    # key can spend it until one is added under Edit account policy.
    test "an import without keys connects an account no key can use yet", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/providers?new=chatgpt")
      upload_codex_login(view, codex_login_file())

      view
      |> form("#codex-import-form",
        codex: %{"extra_models" => "gpt-5.6-sol", "ownership_confirmed" => "true"}
      )
      |> render_submit()

      assert [account] = CodexAccounts.list()
      assert account.policy["key_ids"] == []
    end

    test "a key created inside the connect form is shown once and allowed", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/providers?new=chatgpt")
      upload_codex_login(view, codex_login_file())

      view
      |> form("#codex-import-form", codex: %{"new_key_name" => "codex-laptop"})
      |> render_change()

      view |> element("#codex-import-new-key-create") |> render_click()

      refute Repo.get_by(Key, name: "codex-laptop")
      refute has_element?(view, "#codex-import-new-key-token-value")
      assert has_element?(view, "#codex-login-save[disabled]")
      save_review(view)

      assert %Key{id: key_id} = Repo.get_by!(Key, name: "codex-laptop")
      assert has_element?(view, "#codex-import-new-key-token-value", "ixk_")
      assert has_element?(view, ~s(#codex-import-keys option[value="#{key_id}"][selected]))

      # A second request cannot hide an uncopied token behind a new one.
      render_click(view, "stage_codex_key", %{})
      refute has_element?(view, "#review-bar")
      assert has_element?(view, "#codex-import-new-key-token-value", "ixk_")

      view
      |> form("#codex-import-form",
        codex: %{"extra_models" => "gpt-5.6-sol", "ownership_confirmed" => "true"}
      )
      |> render_submit()

      assert [account] = CodexAccounts.list()
      assert account.policy["key_ids"] == [key_id]

      # Connecting does not take the token away before it is copied; Done does.
      assert has_element?(view, "#codex-import-new-key-token-value", "ixk_")
      view |> element("#codex-import-new-key-dismiss") |> render_click()
      refute has_element?(view, "#codex-import-new-key-token")
    end

    test "Enter in the new-key box stages the key instead of connecting", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/providers?new=chatgpt")
      upload_codex_login(view, codex_login_file())

      view
      |> form("#codex-import-form",
        codex: %{
          "extra_models" => "gpt-5.6-sol",
          "new_key_name" => "codex-enter",
          "ownership_confirmed" => "true"
        }
      )
      |> render_submit()

      refute Repo.get_by(Key, name: "codex-enter")
      assert CodexAccounts.list() == []
      save_review(view)

      assert %Key{id: key_id} = Repo.get_by!(Key, name: "codex-enter")
      assert CodexAccounts.list() == []
      assert has_element?(view, ~s(#codex-import-keys option[value="#{key_id}"][selected]))
    end
  end

  defp codex_login_file do
    auth = %{
      "chatgpt_account_id" => @codex_account,
      "chatgpt_plan_type" => "pro",
      "chatgpt_user_id" => "user-synthetic-codex-0001"
    }

    claims =
      Jason.encode!(%{
        "exp" => System.system_time(:second) + 3_600,
        "https://api.openai.com/auth" => auth
      })

    %{
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => %{
        "access_token" =>
          "synthetic." <> Base.url_encode64(claims, padding: false) <> ".signature",
        "refresh_token" => "synthetic-refresh-token",
        "account_id" => @codex_account
      }
    }
  end

  # A Codex connection whose literal model IDs the catalogue already carries.
  # The ChatGPT Codex backend publishes no model list, so these declarations
  # are what the picker has to work from.
  defp with_codex_backend do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(original || [], :backends, [
        %{
          id: "codex-connection",
          provider: :openai_codex,
          dialect: :responses,
          engine: :cloud,
          base_url: "https://chatgpt.com/backend-api/codex",
          upstream_path: "/responses",
          auth: :client_passthrough,
          models: ["gpt-6-astra", "gpt-5.6-sol", "gpt-5.5"]
        }
      ])
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)
  end

  defp upload_codex_login(view, document) do
    login =
      file_input(view, "#codex-import-form", :codex_auth, [
        %{name: "auth.json", content: Jason.encode!(document), type: "application/json"}
      ])

    render_upload(login, "auth.json")
  end

  defp request!(key, session_id) do
    at = DateTime.utc_now()

    Repo.insert!(%RequestRecord{
      virtual_key_id: key.id,
      status: "ok",
      http_status: 200,
      requested_model: "drill-model",
      resolved_model: "drill-model",
      backend_id: "drill-backend",
      ingress_dialect: "anthropic",
      egress_path: "passthrough",
      session_id: session_id,
      request_class: "main",
      requested_at: at,
      completed_at: at,
      unpriced: true,
      idempotency_key: :crypto.hash(:sha256, session_id),
      chain_id: "drill-chain",
      chain_seq: System.unique_integer([:positive]),
      row_hash: :crypto.hash(:sha256, "row-" <> session_id),
      hash_version: 1,
      inserted_at: at
    })
  end

  defp price_row!(pattern, backend_id) do
    Repo.insert!(
      PriceRow.changeset(%PriceRow{}, %{
        pattern: pattern,
        usage_type: "input",
        usd_per_million: "1.00",
        effective_from: DateTime.utc_now(),
        provenance: "override",
        source_ref: "drill-test",
        backend_id: backend_id
      })
    )
  end

  describe "outputs" do
    test "the free-text tier switch sits with the privacy settings and states its deploy note",
         %{conn: conn} do
      {:ok, view, _html} = live(owner(conn), ~p"/configure/data")

      assert has_element?(view, "#setting-outputs-free_text")

      # The deploy note moved from the row's details to the settings reference.
      {:ok, reference, _html} = live(owner(conn), ~p"/docs/settings-reference")
      assert has_element?(reference, ~s(tr[id="outputs.free_text"]), "may be lowered")
    end

    test "the links-out switch sits beside it, off until the project opts in", %{conn: conn} do
      {:ok, view, _html} = live(owner(conn), ~p"/configure/data")

      assert has_element?(view, "#setting-outputs-external_links")

      {:ok, reference, _html} = live(owner(conn), ~p"/docs/settings-reference")
      assert has_element?(reference, ~s(tr[id="outputs.external_links"]), "captured content")
      refute Outputs.external_links?()
    end
  end

  describe "setting group cards" do
    test "an expanded group's setting rows stay inside their card's column width",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=ask")

      assert has_element?(view, "#setting-ask-enabled.settings-row")

      ask_row_html = view |> element("#setting-ask-enabled") |> render()
      refute ask_row_html =~ "lg:grid-cols-[minmax"

      # The full topology editor remains available behind Advanced.
      {:ok, gateway_view, _html} = live(conn, ~p"/configure/instance?tab=topology")

      gateway_row_html =
        gateway_view |> element("#setting-gateway-topology") |> render()

      refute gateway_row_html =~ "lg:grid-cols-[minmax"

      assert has_element?(
               gateway_view,
               "#settings-advanced-gateway:not([open]) #setting-gateway-topology"
             )
    end
  end

  describe "ask.model picker" do
    alias Ixway.Gateway.{Capability, Registry}
    alias Ixway.Operator.{Settings, SettingsCache}

    setup do
      original = Application.get_env(:ixway, Ixway.Gateway)

      Application.put_env(:ixway, Ixway.Gateway,
        backends: [
          %{
            id: "ollama-cloud",
            dialect: :openai_chat,
            engine: :ollama,
            base_url: "http://127.0.0.1:11434",
            auth: :none,
            models: ["glm-5.2"],
            priority: 10
          }
        ],
        aliases: [],
        intents: [],
        catalog_defaults: %{},
        declared_capabilities: [
          %{backend: "ollama-cloud", model: "glm-5.2", capabilities: [:tools], class: :standard}
        ],
        baseline: nil
      )

      Registry.reload()

      on_exit(fn ->
        Application.put_env(:ixway, Ixway.Gateway, original)
        Registry.reload()
        Capability.replace_declared([])
        :ets.delete(SettingsCache.table(), "ask.model")
      end)

      :ok
    end

    test "lists a seeded catalogue model labeled with its backend and tools support", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=ask")

      # A searchable picker, not a select: the catalogue grows with the backends.
      assert has_element?(view, "#setting-ask-model [phx-hook=IxwayPicker] select")
      assert has_element?(view, "#setting-ask-model select")
      assert has_element?(view, ~s(#setting-ask-model option[value="glm-5.2"]))

      assert has_element?(
               view,
               ~s(#setting-ask-model option[value="glm-5.2"][title*="ollama-cloud"][title*="tools"])
             )
    end

    test "keeps a stale stored value selectable, labeled as not in the catalogue", %{conn: conn} do
      {:ok, _setting} = Settings.put("ask.model", "retired-model", nil, "test")

      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=ask")

      assert has_element?(view, ~s(#setting-ask-model option[value="retired-model"][selected]))

      assert has_element?(
               view,
               ~s(#setting-ask-model option),
               "retired-model (not in catalogue)"
             )
    end

    test "a mounted settings view reloads nonprivacy setting publications", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=ask")
      refute has_element?(view, ~s(#setting-ask-model option[value="published-model"]))

      assert {:ok, _} = Settings.put("ask.model", "published-model", nil, "test")

      assert has_element?(view, ~s(#setting-ask-model option[value="published-model"][selected]))

      assert has_element?(
               view,
               ~s(#setting-ask-model option),
               "published-model (not in catalogue)"
             )
    end

    test "submitting a selection stores it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=ask")

      view
      |> form("#setting-ask-model", setting: %{key: "ask.model", value: "glm-5.2"})
      |> render_submit()

      save_review(view)

      assert Settings.value!("ask.model") == "glm-5.2"
    end
  end

  describe "labeling model and endpoint pickers" do
    alias Ixway.Gateway.Registry
    alias Ixway.Operator.{Settings, SettingsCache}
    alias IxwayWeb.Controls

    @labeling ~w(extract.model extract.base_url)

    setup do
      original = Application.get_env(:ixway, Ixway.Gateway)

      seed = fn backends ->
        Application.put_env(:ixway, Ixway.Gateway,
          backends: backends,
          aliases: [],
          intents: [],
          catalog_defaults: %{},
          declared_capabilities: [],
          baseline: nil
        )

        Registry.reload()
      end

      seed.([
        %{
          id: "gpu-box",
          dialect: :openai_chat,
          engine: :ollama,
          base_url: "http://10.0.0.5:11434",
          auth: :none,
          models: ["qwen3-coder:30b"],
          priority: 10
        }
      ])

      # The endpoint shows only for a direct provider (`LabelingSetup`).
      {:ok, _} = Settings.put("extract.backend", "openai", nil, "settings-live-test")

      on_exit(fn ->
        Application.put_env(:ixway, Ixway.Gateway, original)
        Registry.reload()
        Enum.each(["extract.backend" | @labeling], &SettingsCache.delete/1)
      end)

      %{seed: seed}
    end

    test "both rows are pickers of known values with an Other entry, not text boxes", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      for dom <- ~w(extract-model extract-base_url) do
        assert has_element?(
                 view,
                 "#setting-#{dom} [data-other-picker] [phx-hook=IxwayPicker] select"
               )

        assert has_element?(view, ~s(#setting-#{dom} option[value=__other__]))
        refute has_element?(view, ~s(#setting-#{dom} input[name="setting[value]"][type=text]))
      end

      assert has_element?(
               view,
               ~s(#setting-extract-model option[value="qwen3-coder:30b"][title*="gpu-box"])
             )

      assert has_element?(
               view,
               ~s(#setting-extract-base_url option[value="http://10.0.0.5:11434/v1"])
             )

      assert has_element?(
               view,
               ~s(#setting-extract-base_url input[type=url][name="setting[value_other]"])
             )
    end

    test "a listed model and a typed one each save through the review bar", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      view
      |> form("#setting-extract-model",
        setting: %{key: "extract.model", value: "qwen3-coder:30b", value_other: ""}
      )
      |> render_change()

      save_review(view)
      assert Settings.value!("extract.model") == "qwen3-coder:30b"

      view
      |> form("#setting-extract-model",
        setting: %{key: "extract.model", value: Controls.other_value(), value_other: "glm-5.2"}
      )
      |> render_change()

      save_review(view)
      assert Settings.value!("extract.model") == "glm-5.2"

      # Not in the list, so it reads back as Other with its text.
      assert has_element?(
               view,
               ~s(#setting-extract-model option[value=__other__][selected])
             )

      assert has_element?(
               view,
               ~s(#setting-extract-model input[name="setting[value_other]"][value="glm-5.2"])
             )
    end

    test "a typed endpoint saves, and Not set clears it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      view
      |> form("#setting-extract-base_url",
        setting: %{
          key: "extract.base_url",
          value: Controls.other_value(),
          value_other: "https://llm.example.com/v1"
        }
      )
      |> render_change()

      save_review(view)
      assert Settings.value!("extract.base_url") == "https://llm.example.com/v1"

      view
      |> form("#setting-extract-base_url",
        setting: %{key: "extract.base_url", value: "", value_other: ""}
      )
      |> render_change()

      save_review(view)
      assert Settings.value!("extract.base_url") == nil
    end

    test "an empty catalogue still renders, with Not set and Other", %{conn: conn, seed: seed} do
      seed.([])

      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      assert has_element?(view, ~s(#setting-extract-model option[value=""]))
      assert has_element?(view, ~s(#setting-extract-model option[value=__other__]))

      refute has_element?(
               view,
               ~s(#setting-extract-model option[value="qwen3-coder:30b"])
             )
    end
  end
end
