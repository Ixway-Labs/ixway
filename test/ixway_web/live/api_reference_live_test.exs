defmodule IxwayWeb.APIReferenceLiveTest do
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  describe "signed in" do
    setup :register_and_log_in_user

    test "renders version-matched contracts and download links", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/api-docs")

      assert html =~ "Provider schemas remain provider-owned"
      assert has_element?(view, "a[href='/openapi.json']", "OpenAPI 3.1")
      assert has_element?(view, "a[href='/.well-known/ixway']", "Instance descriptor")
      assert has_element?(view, "#api-dialects", "responses")
      assert has_element?(view, "#operation-listModels", "/v1/models")
      assert has_element?(view, "#operation-createHarnessBundle", "/api/admin/harness-bundles")
      assert has_element?(view, "header a[href='/docs']")
      refute has_element?(view, "#user-menu a[href='/api-docs']")
      assert has_element?(view, "#api-admin-auth", "scoped platform key")
      assert has_element?(view, "#api-admin-auth", "custodian authority")
    end

    test "each operation links to itself and opens its OpenAPI entry", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/api-docs")

      # Formerly undocumented surfaces are listed like every other.
      assert has_element?(view, "#operation-runQuery", "/api/admin/query")
      assert has_element?(view, "#operation-createPrincipal", "/api/admin/org/principals")
      assert has_element?(view, "#operation-recordRoutingFeedback", "/v1/ixway/feedback")
      assert has_element?(view, "#operation-managementCapabilities", "management assertion")

      assert has_element?(
               view,
               "#operation-bindManagementTrust",
               "deployment bootstrap credential"
             )

      assert has_element?(view, ~s(#operation-runQuery a[href="#operation-runQuery"]))
      assert has_element?(view, "#operation-runQuery-entry summary", "OpenAPI entry")
      assert has_element?(view, "#operation-runQuery-entry pre", ~s("operationId": "runQuery"))
      assert has_element?(view, "#operation-runQuery-entry pre", "AdminBearer")
      assert has_element?(view, ~s(#api-groups a[href="#api-organization"]), "Organization")
    end

    test "links the guides the SDK READMEs point at", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/api-docs")

      # Each opens a page the public site is built from, so none can 404.
      published = Enum.map(Mix.Project.get!().site_guides(), &Path.basename(&1, ".md"))

      for guide <-
            ~w(api api-keys route-economics routing-and-batches execution-observability metrics) do
        assert guide in published

        assert has_element?(
                 view,
                 ~s(#api-guides a[href="https://docs.ixway.ai/#{guide}.html"][target="_blank"])
               )
      end

      # A guide the configuration guide covers opens in-app, matching this
      # install's version, not the public site.
      assert has_element?(
               view,
               ~s(#api-guides a[href="/docs/providers-and-models#adding-a-provider"]),
               "Managed routing setup"
             )

      refute has_element?(view, ~s(#api-guides a[href$="managed-routing.md"]))
      refute has_element?(view, ~s(#api-guides a[href^="/docs/"][target]))
    end
  end
end
