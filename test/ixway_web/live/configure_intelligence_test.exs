defmodule IxwayWeb.ConfigureIntelligenceTest do
  @moduledoc """
  Settings › Intelligence: the readiness checklist above the tabs, the five
  tabs, and the labeling setup that replaced the separate backend, model,
  endpoint and credential rows.
  """

  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest
  import IxwayWeb.ConfigureReview

  alias Ixway.Gateway.{Key, Keys, Registry}
  alias Ixway.Intel.Models
  alias Ixway.Operator.{SettingPresentation, Settings, SettingsCache}
  alias Ixway.Repo
  alias IxwayWeb.Configure.IntelligenceArea
  alias IxwayWeb.Controls

  @extract_keys ~w(extract.backend extract.model extract.base_url extract.api_key_secret
                   extract.gateway_key_secret extract.gateway_url extract.escalation
                   extract.classification_key_secret extract.session_tier
                   extract.ephemeral extract.decisions gateway.raw_capture ask.enabled
                   query.enabled intel.embedder intel.model_repo intel.model_revision)

  setup %{conn: conn} do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "cloud",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "https://api.anthropic.example",
          auth: :none,
          models: [
            "claude-haiku-4-5",
            "claude-sonnet-5",
            "claude-opus-5",
            "mystery-1",
            "gpt-5-nano",
            "gemma4:31b"
          ],
          priority: 10
        }
      ],
      aliases: [],
      intents: [],
      catalog_defaults: %{},
      declared_capabilities: [
        %{
          backend: "cloud",
          model: "claude-haiku-4-5",
          class: :light,
          capabilities: [:completion]
        },
        %{
          backend: "cloud",
          model: "claude-sonnet-5",
          class: :standard,
          capabilities: [:completion]
        },
        %{
          backend: "cloud",
          model: "claude-opus-5",
          class: :frontier,
          capabilities: [:completion]
        },
        %{backend: "cloud", model: "gpt-5-nano", class: :light, capabilities: [:completion]}
      ],
      baseline: nil
    )

    Registry.reload()
    # Keys are read from ETS; another test's role key must not answer here.
    Keys.warm_cache()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      Enum.each(@extract_keys, &SettingsCache.delete/1)
    end)

    %{conn: log_in_user(conn, user_fixture(%{role: "owner"}))}
  end

  defp put!(key, value), do: {:ok, _} = Settings.put(key, value, nil, "intelligence-test")

  describe "tabs" do
    test "Features is a status table and each row links to its settings", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence")

      for tab <- ~w(overview connections advanced),
          do: assert(has_element?(view, "#settings-tab-#{tab}"))

      # Extraction is the table's first group, not a second tab repeating it.
      refute has_element?(view, "#settings-tab-extraction")
      assert has_element?(view, "#settings-tab-overview[aria-current=page]", "Features")

      # Every row has a visible, focusable Settings link that is also the
      # row's click target; nothing on the row works only on click.
      for {id, path} <- [
            {"extraction", "/configure/intelligence?tab=labeling"},
            {"labels", "/configure/intelligence?tab=labeling"},
            {"sessions", "/configure/intelligence?tab=labeling"},
            {"categories", "/configure/intelligence?tab=categories"},
            {"ask", "/configure/intelligence?tab=ask"},
            {"explore", "/configure/intelligence?tab=ask"},
            {"fingerprints", "/configure/intelligence?tab=local"},
            {"routing", "/configure/routing?tab=judges"}
          ] do
        assert has_element?(
                 view,
                 ~s(#intel-feature-#{id} a#intel-open-#{id}[data-row-link][href="#{path}"]),
                 "Settings"
               ),
               id

        assert has_element?(view, "#intel-feature-#{id} #intel-state-#{id}.badge"), id
      end

      # Secondary destinations sit in the row's ⋯ menu.
      assert has_element?(
               view,
               ~s(#intel-menu-labels a#intel-choose-labels[href*="tab=connections"][href*="feature=labeling"])
             )

      assert has_element?(view, "#intel-menu-routing a", "Chat judge profiles")
      refute has_element?(view, "#intel-menu-explore")
      refute has_element?(view, "#setting-ask-enabled")
    end

    test "extraction groups labels, session summaries and categories under one rollup", %{
      conn: conn
    } do
      put!("extract.backend", "self")
      put!("extract.model", "claude-haiku-4-5")
      put!("gateway.raw_capture", true)

      {:ok, view, html} = live(conn, ~p"/configure/intelligence")

      ids =
        html
        |> LazyHTML.from_document()
        |> LazyHTML.query("#intel-group-extraction tr")
        |> Enum.map(&(&1 |> LazyHTML.attribute("id") |> hd()))

      assert ids ==
               ~w(intel-feature-extraction intel-feature-labels intel-feature-sessions intel-feature-categories)

      # No extraction key, so labeling needs setup and so do the parts that wait on it.
      assert has_element?(view, "#intel-state-labels[data-state=needs_setup]", "Needs setup")
      assert has_element?(view, "#intel-state-extraction[data-state=needs_setup]", "Needs setup")
      assert has_element?(view, "#intel-why-labels", "labeling key")
      assert has_element?(view, "#intel-why-extraction", "0 of 3 components ready")

      # The key configuration is the model and how it is reached.
      assert has_element?(view, "#intel-config-labels", "claude-haiku-4-5 through ixway")
      assert has_element?(view, "#intel-config-extraction", "claude-haiku-4-5 through ixway")
      assert has_element?(view, "#intel-config-sessions", "Same model as labels")

      # Ask and the rest stay their own rows.
      refute has_element?(view, "#intel-group-extraction #intel-feature-ask")
    end

    test "the retired Extraction address opens Features, and feature pages lead back to it", %{
      conn: conn
    } do
      put!("extract.backend", "off")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=extraction")

      assert has_element?(view, "#settings-tab-overview[aria-current=page]")
      assert has_element?(view, "#intel-state-extraction[data-state=off]", "Off")

      for id <- ~w(labels sessions categories),
          do: assert(has_element?(view, "#intel-feature-#{id}[data-state=off]"))

      for tab <- ~w(labeling categories ask local) do
        {:ok, page, _html} = live(conn, "/configure/intelligence?tab=#{tab}")
        assert has_element?(page, "#settings-tab-overview[aria-current=page]"), tab

        assert has_element?(
                 page,
                 ~s(a[href="/configure/intelligence"]),
                 "Intelligence features"
               ),
               tab
      end
    end

    test "a row that needs setup says what is missing in the table", %{conn: conn} do
      put!("intel.embedder", "serving")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence")

      assert has_element?(view, "#intel-state-fingerprints[data-state=needs_setup]")

      assert has_element?(
               view,
               "#intel-feature-fingerprints #intel-needs-fingerprints",
               "Pinned model revision is empty"
             )

      # Ready and Off rows carry no such line.
      refute has_element?(view, "#intel-needs-explore")
    end

    test "the extraction rollup is Ready only when every part is" do
      rollup = fn states ->
        IntelligenceArea.rollup(for state <- states, do: %{state: state})
      end

      assert rollup.([:ready, :ready, :ready]) == :ready
      assert rollup.([:ready, :off, :ready]) == :partial
      assert rollup.([:ready, :needs_setup, :needs_setup]) == :partial
      assert rollup.([:needs_setup, :off, :needs_setup]) == :needs_setup
      assert rollup.([:off, :off, :off]) == :off
    end

    test "each tab renders its own rows and no other tab's", %{conn: conn} do
      for {tab, here, elsewhere} <- [
            {"labeling", "setting-extract-session_tier", "setting-ask-enabled"},
            {"categories", "intelligence-categories", "setting-extract-session_tier"},
            {"ask", "setting-query-enabled", "setting-intel-embedder"},
            {"local", "setting-intel-embedder", "setting-sessions-settle_after_seconds"},
            {"advanced", "setting-sessions-settle_after_seconds", "labeling-setup"}
          ] do
        {:ok, view, _html} = live(conn, "/configure/intelligence?tab=#{tab}")
        assert has_element?(view, "##{here}"), "#{here} on #{tab}"
        refute has_element?(view, "##{elsewhere}"), "#{elsewhere} not on #{tab}"
      end
    end

    test "the Categories tab mounts the decisions editor", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=categories")
      assert has_element?(view, "#intelligence-categories h2", "Category Source")
      assert has_element?(view, "#intelligence-categories form")
    end

    test "the shared readiness checklist opens on Labeling", %{conn: conn} do
      for tab <- ~w(labeling categories ask local advanced) do
        {:ok, view, _html} = live(conn, "/configure/intelligence?tab=#{tab}")
        assert has_element?(view, "#intelligence-readiness") == (tab == "labeling"), tab
      end
    end

    test "settings are placed on the tab that holds their feature" do
      for {key, tab} <- [
            {"extract.backend", "labeling"},
            {"extract.model", "labeling"},
            {"extract.escalation", "labeling"},
            {"extract.call_top_n", "labeling"},
            {"extract.decisions", "categories"},
            {"ask.model", "ask"},
            {"query.max_window_days", "ask"},
            {"intel.ladder_threshold", "local"},
            {"classify.spawn_tools", "advanced"},
            {"sessions.min_bridge_chars", "advanced"},
            {"inference_debt.min_occurrences", "advanced"}
          ],
          do: assert(SettingPresentation.area(key) == %{area: "intelligence", tab: tab}, key)

      assert SettingPresentation.area("query.prose_visible") == %{area: "data", tab: nil}
    end

    test "an old address and a setting anchor land on the tab that renders it", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/configure/intelligence?section=insights")
      assert has_element?(view, "#labeling-setup")

      locations =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#settings-workspace")
        |> LazyHTML.attribute("data-settings-locations")
        |> hd()
        |> Jason.decode!()

      assert locations["setting-ask-model"] == "/configure/intelligence?tab=ask#setting-ask-model"

      assert locations["setting-intel-embedder"] ==
               "/configure/intelligence?tab=local#setting-intel-embedder"

      assert locations["setting-extract-model"] ==
               "/configure/intelligence?tab=labeling#setting-extract-model"
    end
  end

  describe "readiness" do
    test "labeling through ixway without an extraction key needs setup, with a fix", %{
      conn: conn
    } do
      put!("extract.backend", "self")
      put!("extract.model", "claude-haiku-4-5")
      put!("gateway.raw_capture", true)

      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      assert has_element?(view, "#intelligence-readiness-row-labels[data-state=needs_setup]")
      assert has_element?(view, "#intelligence-readiness-row-labels", "Needs setup")
      assert has_element?(view, "#intelligence-readiness-row-labels", "labeling key")

      # The fix opens the Labeling tab at the key's line.
      assert has_element?(
               view,
               ~s(#intelligence-readiness-fix-labels[href="/configure/intelligence?tab=labeling#labeling-key"])
             )

      # Creating the key stages it in the page's draft; Save creates it.
      view |> element("#intelligence-readiness-create-key-extraction") |> render_click()
      refute Repo.get_by(Key, role: "extraction")
      assert has_element?(view, "#review-bar")

      save_review(view)
      assert %Key{status: "active"} = Repo.get_by(Key, role: "extraction")

      assert has_element?(
               view,
               "#intelligence-readiness-row-labels[data-state=needs_setup]",
               "no labeling queue"
             )
    end

    test "what needs attention leads, and ready features share one line", %{conn: conn} do
      put!("extract.backend", "off")
      put!("query.enabled", true)
      {:ok, view, html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      # Something is not ready, so the checklist renders open.
      assert has_element?(view, "details#intelligence-readiness[open]")

      # Explore is ready: it sits in the shared line, with no detail sentence of its own.
      assert has_element?(
               view,
               "#intelligence-readiness-ready #intelligence-readiness-row-explore[data-state=ready]"
             )

      refute has_element?(view, "#intelligence-readiness-row-explore .ix-setup-detail")

      # A row that is not ready keeps its own line and says what is lost.
      assert has_element?(view, "#intelligence-readiness-row-labels .ix-setup-detail")

      rank = %{"needs_setup" => 0, "off" => 1, "ready" => 2}

      order =
        html
        |> LazyHTML.from_document()
        |> LazyHTML.query("#intelligence-readiness [data-state]")
        |> Enum.map(&(&1 |> LazyHTML.attribute("data-state") |> hd()))

      assert length(order) == 7
      assert order == Enum.sort_by(order, &Map.fetch!(rank, &1))
    end

    test "labeling off is Off, and everything that hangs on it says so", %{conn: conn} do
      put!("extract.backend", "off")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      assert has_element?(view, "#intelligence-readiness-row-labels[data-state=off]")
      assert has_element?(view, "#intelligence-readiness-row-labels", "Off")
      assert has_element?(view, "#intelligence-readiness-row-sessions[data-state=off]")
      assert has_element?(view, "#intelligence-readiness-row-categories[data-state=off]")
    end

    test "session summaries are Off by choice, then wait for a labeling worker", %{conn: conn} do
      {:ok, _key, _token} = Keys.create_key(%{name: "labeler", role: "extraction"})
      put!("extract.backend", "self")
      put!("extract.model", "claude-haiku-4-5")
      put!("gateway.raw_capture", true)
      put!("extract.session_tier", false)

      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      assert has_element?(
               view,
               "#intelligence-readiness-row-labels[data-state=needs_setup]",
               "no labeling queue"
             )

      assert has_element?(view, "#intelligence-readiness-row-sessions[data-state=off]")

      assert has_element?(
               view,
               "#intelligence-readiness-row-sessions",
               "Sessions show no summary or outcome"
             )

      assert has_element?(
               view,
               ~s(#intelligence-readiness-fix-sessions[href="/configure/intelligence?tab=labeling#setting-extract-session_tier"])
             )

      put!("extract.session_tier", true)
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      assert has_element?(
               view,
               "#intelligence-readiness-row-sessions[data-state=needs_setup]",
               "wait on turn labels"
             )
    end

    test "another gateway's address with no gateway credential needs setup", %{conn: conn} do
      # This node's own key would be enough here; another gateway needs its own.
      {:ok, _key, _token} = Keys.create_key(%{name: "labeler", role: "extraction"})
      put!("extract.backend", "self")
      put!("extract.model", "claude-haiku-4-5")
      put!("gateway.raw_capture", true)

      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      assert has_element?(
               view,
               "#intelligence-readiness-row-labels[data-state=needs_setup]",
               "no labeling queue"
             )

      put!("extract.gateway_url", "https://other-gateway.example")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      assert has_element?(view, "#intelligence-readiness-row-labels[data-state=needs_setup]")
      assert has_element?(view, "#intelligence-readiness-row-labels", "gateway credential")

      assert has_element?(
               view,
               ~s(#intelligence-readiness-fix-labels[href="/configure/intelligence?tab=labeling#setting-extract-gateway_key_secret"])
             )

      refute has_element?(view, "#intelligence-readiness-create-key-extraction")
    end

    test "labels with nothing stored to read need setup", %{conn: conn} do
      {:ok, _key, _token} = Keys.create_key(%{name: "labeler", role: "extraction"})
      put!("extract.backend", "self")
      put!("extract.model", "claude-haiku-4-5")
      put!("gateway.raw_capture", false)
      put!("extract.ephemeral", false)

      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")
      assert has_element?(view, "#intelligence-readiness-row-labels[data-state=needs_setup]")
    end

    test "local fingerprinting unconfigured is Off and links to its tab", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      assert has_element?(view, "#intelligence-readiness-row-fingerprints[data-state=off]")

      assert has_element?(
               view,
               ~s(#intelligence-readiness-fix-fingerprints[href="/configure/intelligence?tab=local#setting-intel-embedder"])
             )
    end

    test "fingerprinting chosen without a pinned revision needs setup", %{conn: conn} do
      put!("intel.embedder", "serving")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      # The default model is a listed one, so the row names its pin.
      assert has_element?(
               view,
               "#intelligence-readiness-row-fingerprints[data-state=needs_setup]",
               "Choose the recommended revision (1110a24) for all-MiniLM-L6-v2"
             )

      assert has_element?(
               view,
               ~s(#intelligence-readiness-fix-fingerprints[href="/configure/intelligence?tab=local#setting-intel-model_revision"])
             )
    end

    test "Explore follows query.enabled", %{conn: conn} do
      put!("query.enabled", false)
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")
      assert has_element?(view, "#intelligence-readiness-row-explore[data-state=off]")
    end

    test "categories from System One with a missing connection need setup", %{conn: conn} do
      {:ok, _key, _token} = Keys.create_key(%{name: "labeler", role: "extraction"})
      put!("extract.backend", "self")
      put!("extract.model", "claude-haiku-4-5")
      put!("gateway.raw_capture", true)

      put!("extract.decisions", %{
        "enabled" => true,
        "profile" => "gone",
        "key_ids" => [Ecto.UUID.generate()],
        "epoch" => "1"
      })

      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      assert has_element?(view, "#intelligence-readiness-row-categories[data-state=needs_setup]")
      assert has_element?(view, "#intelligence-readiness-row-categories", "gone")

      assert has_element?(
               view,
               ~s(#intelligence-readiness-fix-categories[href="/configure/intelligence?tab=categories#categories-connection"])
             )
    end

    test "categories from System One while labeling is off need setup", %{conn: conn} do
      put!("extract.backend", "off")

      put!("extract.decisions", %{
        "enabled" => true,
        "profile" => "gone",
        "key_ids" => [Ecto.UUID.generate()],
        "epoch" => "1"
      })

      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      assert has_element?(view, "#intelligence-readiness-row-categories[data-state=needs_setup]")

      assert has_element?(
               view,
               "#intelligence-readiness-row-categories",
               "labeling is not running"
             )
    end
  end

  describe "labeling setup" do
    test "through ixway shows the route and hides the provider fields", %{conn: conn} do
      put!("extract.backend", "self")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      assert has_element?(view, "#setting-extract-model")
      assert has_element?(view, "#labeling-remote-gateway #setting-extract-gateway_key_secret")
      refute has_element?(view, "#setting-extract-base_url")
      refute has_element?(view, "#setting-extract-api_key_secret")
      refute has_element?(view, "#labeling-wire")
    end

    test "direct shows the provider fields and hides the gateway ones", %{conn: conn} do
      put!("extract.backend", "anthropic")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      assert has_element?(view, "#labeling-wire")
      assert has_element?(view, "#setting-extract-base_url")
      assert has_element?(view, "#setting-extract-api_key_secret")
      assert has_element?(view, "#setting-extract-model")
      refute has_element?(view, "#labeling-remote-gateway")
      refute has_element?(view, "#setting-extract-gateway_key_secret")
      refute has_element?(view, "#labeling-key")
    end

    test "off shows no field at all", %{conn: conn} do
      put!("extract.backend", "off")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      refute has_element?(view, "#setting-extract-model")
      refute has_element?(view, "#setting-extract-base_url")
      refute has_element?(view, "#labeling-remote-gateway")
    end

    test "the path stages into the page's draft and the fields follow it before Save", %{
      conn: conn
    } do
      put!("extract.backend", "self")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      view
      |> form("#setting-extract-backend", setting: %{key: "extract.backend", value: "openai"})
      |> render_change()

      # Staged, not saved: the review bar counts it and the fields follow the draft.
      assert has_element?(view, "#review-bar")
      assert Settings.value!("extract.backend") == "self"
      assert has_element?(view, "#setting-extract-base_url")
      refute has_element?(view, "#labeling-remote-gateway")

      save_review(view)
      assert Settings.value!("extract.backend") == "openai"
    end

    test "another gateway's address is edited in the fold and staged into the draft", %{
      conn: conn
    } do
      put!("extract.backend", "self")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      assert has_element?(view, "#labeling-remote-gateway #setting-extract-gateway_url")
      assert has_element?(view, "#labeling-remote-gateway #setting-extract-gateway_key_secret")
      refute has_element?(view, "#review-bar")

      view
      |> form("#setting-extract-gateway_url",
        setting: %{key: "extract.gateway_url", value: "https://other-gateway.example"}
      )
      |> render_change()

      assert has_element?(view, "#review-bar")
      assert has_element?(view, "#staged-extract-gateway_url")
      assert Settings.value!("extract.gateway_url") == nil

      save_review(view)
      assert Settings.value!("extract.gateway_url") == "https://other-gateway.example"
    end

    test "the ladder is offered only when local fingerprinting is configured", %{conn: conn} do
      put!("extract.backend", "self")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")
      refute has_element?(view, ~s(#setting-extract-backend input[value=ladder]))

      put!("extract.backend", "ladder")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")
      # A saved ladder still shows, so the page never hides what is in force.
      assert has_element?(view, ~s(#setting-extract-backend input[value=ladder][checked]))
      assert has_element?(view, "#setting-extract-escalation")
    end

    test "the curated recommendations lead, then light, then undeclared; larger are hidden",
         %{conn: conn} do
      put!("extract.backend", "self")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      labels =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#setting-extract-model option")
        |> LazyHTML.attribute("value")

      listed = Enum.filter(labels, &(&1 in ~w(gemma4:31b gpt-5-nano claude-haiku-4-5 mystery-1)))
      assert listed == ~w(gemma4:31b gpt-5-nano claude-haiku-4-5 mystery-1), inspect(labels)

      # Standard and frontier are hidden from the picker, not refused.
      refute "claude-sonnet-5" in labels
      refute "claude-opus-5" in labels
      # Not served here, so not offered.
      refute "gemini-2.5-flash-lite" in labels

      option = &~s(#setting-extract-model option[value="#{&1}"])
      assert has_element?(view, option.("gemma4:31b") <> "[title*='Most tested']")
      assert has_element?(view, option.("gpt-5-nano") <> "[title*='Recommended']")
      refute has_element?(view, option.("claude-haiku-4-5") <> "[title*='Recommended']")
      assert has_element?(view, option.("mystery-1") <> "[title*='size not known']")
    end

    test "a saved frontier model still shows, as Other, with the warning", %{conn: conn} do
      put!("extract.backend", "self")
      put!("extract.model", "claude-opus-5")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      assert has_element?(view, ~s(#value-extract-model-other-input[value="claude-opus-5"]))
      assert has_element?(view, "#labeling-model-warning[data-class=frontier]")
    end

    test "a standard model warns with an estimate or says why there is none", %{conn: conn} do
      put!("extract.backend", "self")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      view
      |> form("#setting-extract-model",
        setting: %{key: "extract.model", value: "__other__", value_other: "claude-sonnet-5"}
      )
      |> render_change()

      assert has_element?(view, "#labeling-model-warning[data-class=standard]")
      assert has_element?(view, "#labeling-model-warning", "No labeling traffic")
    end

    test "a frontier model typed as Other warns, the review dialog repeats it; Save is not blocked",
         %{
           conn: conn
         } do
      put!("extract.backend", "self")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

      view
      |> form("#setting-extract-model",
        setting: %{key: "extract.model", value: "__other__", value_other: "claude-opus-5"}
      )
      |> render_change()

      assert has_element?(view, "#labeling-model-warning[data-class=frontier]")

      view |> element("#review-bar-review") |> render_click()

      assert has_element?(
               view,
               ~s(#review-dialog [data-consequence="extract.model"]),
               "frontier"
             )

      save_review(view)
      assert Settings.value!("extract.model") == "claude-opus-5"
    end

    test "a light model shows no warning", %{conn: conn} do
      put!("extract.backend", "self")
      put!("extract.model", "claude-haiku-4-5")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")
      refute has_element?(view, "#labeling-model-warning")
    end
  end

  describe "authority" do
    test "a role without operator powers cannot create a key or stage through a forged event",
         %{conn: _conn} do
      conn = log_in_user(build_conn(), user_fixture(%{role: "security_admin"}))
      {:ok, view, _html} = live(conn, ~p"/configure/setup")

      render_hook(view, "stage_role_key", %{"role" => "extraction"})

      render_hook(view, "stage_setting", %{
        "setting" => %{"key" => "extract.backend", "value" => "self"}
      })

      refute Repo.get_by(Key, role: "extraction")
      refute has_element?(view, "#review-bar")
    end

    test "a role without intelligence authority cannot stage another gateway's address",
         %{conn: _conn} do
      conn = log_in_user(build_conn(), user_fixture(%{role: "security_admin"}))
      {:ok, view, _html} = live(conn, ~p"/configure/setup")

      render_hook(view, "stage_setting", %{
        "setting" => %{"key" => "extract.gateway_url", "value" => "https://attacker.example"}
      })

      refute has_element?(view, "#review-bar")
      assert Settings.value!("extract.gateway_url") == nil
    end

    test "only ixway's own roles can be staged from the checklist", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")
      render_hook(view, "stage_role_key", %{"role" => "admin"})
      refute has_element?(view, "#review-bar")
    end

    test "an operator whose sign-in lapsed cannot stage a key", %{conn: _conn} do
      user = user_fixture(%{role: "operator"})

      conn =
        log_in_user(build_conn(), user, token_method: "magic_link")

      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")
      render_hook(view, "stage_role_key", %{"role" => "extraction"})
      refute has_element?(view, "#review-bar")
    end
  end

  describe "local intelligence" do
    @l12 "sentence-transformers/all-MiniLM-L12-v2"
    @l12_pin "a50ef00143b4d5391434df20ae11632588ac25be"

    test "the status line names what is missing and links to it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=local")
      assert has_element?(view, "#settings-readiness-intel[data-state=off]", "Off")

      assert has_element?(
               view,
               ~s(#settings-readiness-intel-fix[href="/configure/intelligence?tab=local#setting-intel-embedder"]),
               "Turn on"
             )

      put!("intel.embedder", "serving")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=local")

      assert has_element?(
               view,
               "#settings-readiness-intel[data-state=needs_setup]",
               "Pinned model revision is empty"
             )

      assert has_element?(
               view,
               ~s(#settings-readiness-intel-fix[href="/configure/intelligence?tab=local#setting-intel-model_revision"]),
               "Pin a revision"
             )
    end

    test "the status line follows a save on the page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=local")
      assert has_element?(view, "#settings-readiness-intel[data-state=off]")

      view
      |> form("#setting-intel-embedder", setting: %{key: "intel.embedder", value: "serving"})
      |> render_change()

      save_review(view)
      assert has_element?(view, "#settings-readiness-intel[data-state=needs_setup]")
    end

    test "the model is chosen from the listed models and the revision offers its pin", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=local")

      for model <- Models.all() do
        assert has_element?(
                 view,
                 ~s(#setting-intel-model_repo select option[value="#{model.repo}"]),
                 model.label
               )
      end

      # Any other repository stays enterable.
      assert has_element?(view, ~s(#setting-intel-model_repo input[name="setting[value_other]"]))

      assert has_element?(
               view,
               ~s(#setting-intel-model_revision select option[value="1110a243fdf4706b3f48f1d95db1a4f5529b4d41"]),
               "1110a24 · recommended"
             )
    end

    test "choosing a listed model stages its pinned revision beside it", %{conn: conn} do
      put!("intel.embedder", "serving")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=local")

      view
      |> form("#setting-intel-model_repo", setting: %{key: "intel.model_repo", value: @l12})
      |> render_change()

      # Both are staged, not saved, and the revision offers the new model's pin.
      assert has_element?(view, "#setting-intel-model_revision[data-dirty=true]")

      assert has_element?(
               view,
               ~s(#setting-intel-model_revision select option[value="#{@l12_pin}"][selected])
             )

      assert Settings.value!("intel.model_revision") == nil

      save_review(view)
      assert Settings.value!("intel.model_repo") == @l12
      assert Settings.value!("intel.model_revision") == @l12_pin
    end

    test "an unlisted model clears a listed pin but keeps the operator's own", %{conn: conn} do
      put!("intel.model_revision", @l12_pin)
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=local")

      view
      |> form("#setting-intel-model_repo",
        setting: %{
          key: "intel.model_repo",
          value: Controls.other_value(),
          value_other: "acme/encoder"
        }
      )
      |> render_change()

      save_review(view)
      assert Settings.value!("intel.model_repo") == "acme/encoder"
      assert Settings.value!("intel.model_revision") == nil

      put!("intel.model_revision", "abc1234")
      {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=local")

      view
      |> form("#setting-intel-model_repo",
        setting: %{
          key: "intel.model_repo",
          value: Controls.other_value(),
          value_other: "acme/encoder-2"
        }
      )
      |> render_change()

      refute has_element?(view, "#setting-intel-model_revision[data-dirty=true]")
    end
  end
end
