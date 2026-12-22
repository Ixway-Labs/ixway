defmodule IxwayWeb.ConfigureAIBOMTest do
  @moduledoc """
  Settings › Data & Privacy › Bill of materials (ADR-0297): the editor
  stages both declaration documents through the shared review and Save,
  binds a supplier declaration to its backend, lists a declaration whose
  backend is gone, and is open only to readers who may manage Data &
  Privacy.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures
  import IxwayWeb.ConfigureReview

  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Operator.{SettingChange, Settings, SettingsCache}
  alias Ixway.Repo
  alias IxwayWeb.Configure.Search

  setup do
    original = Registry.snapshot()
    on_exit(fn -> Registry.restore(original) end)

    on_exit(fn ->
      for key <- ~w(aibom.document aibom.suppliers), do: SettingsCache.delete(key)
    end)

    :ok =
      Registry.put_backend(%Backend{
        id: "decl-cloud",
        provider: :anthropic,
        base_url: "https://api.anthropic.com",
        auth: :none,
        models: ["claude-sonnet-5"]
      })

    :ok
  end

  defp signed_in(conn, role) do
    user = user_fixture(%{role: role})
    %{conn: log_in_user(conn, user), user: user}
  end

  defp row(id), do: "#aibom-supplier-form-#{:erlang.phash2(id)}"

  describe "a security administrator" do
    setup %{conn: conn}, do: signed_in(conn, "security_admin")

    test "stages author, subject and a supplier declaration, and saves them as one", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/data")
      assert has_element?(view, "#bill-of-materials")

      view
      |> form("#aibom-document-form",
        document: %{
          org_name: "Example Org",
          org_url: "https://example.org",
          subject_name: "Support assistant",
          default_tlp: "GREEN"
        }
      )
      |> render_submit()

      view
      |> form(row("decl-cloud"),
        supplier: %{
          region: "us-east-1",
          region_as_of: "2026-09-01",
          training_use: "no_training",
          classification: "confidential",
          terms_name: "Commercial Terms",
          terms_url: "https://example.com/terms",
          terms_ref: "https://example.com/terms"
        }
      )
      |> render_submit()

      assert has_element?(view, "#review-bar-save")
      save_review(view)

      assert %{
               "organization" => %{"name" => "Example Org", "url" => "https://example.org"},
               "subject" => %{"name" => "Support assistant"},
               "default_tlp" => "GREEN"
             } = Settings.value!("aibom.document")

      assert %{
               "decl-cloud" => %{
                 "region" => %{"value" => "us-east-1", "evidence" => %{"as_of" => "2026-09-01"}},
                 "training_use" => %{"value" => "no_training"},
                 "classification" => %{"value" => "confidential"},
                 "terms" => %{"name" => "Commercial Terms"},
                 "bound" => %{
                   "provider" => "anthropic",
                   "endpoint" => "https://api.anthropic.com"
                 }
               }
             } = Settings.value!("aibom.suppliers")

      keys = Repo.all(from c in SettingChange, select: c.setting_key)
      assert "aibom.document" in keys and "aibom.suppliers" in keys
    end

    test "an email address is refused before anything is staged", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/data")

      html =
        view
        |> form("#aibom-document-form", document: %{org_name: "Jane <jane@example.org>"})
        |> render_submit()

      assert html =~ "email address"
      assert has_element?(view, "#aibom-declarations-error")
      assert Settings.value!("aibom.document") == %{}
    end

    test "a declaration whose backend is gone is listed, and can be removed", %{conn: conn} do
      {:ok, _} =
        Settings.put("aibom.suppliers", %{
          "retired-backend" => %{"supplier" => %{"name" => "Old hosting"}}
        })

      {:ok, view, _html} = live(conn, ~p"/configure/data")
      orphan = "#aibom-supplier-orphan-#{:erlang.phash2("retired-backend")}"
      assert has_element?(view, orphan, "No longer configured")

      view
      |> element("#aibom-supplier-remove-#{:erlang.phash2("retired-backend")}")
      |> render_click()

      save_review(view)
      assert Settings.value!("aibom.suppliers") == %{}
    end

    test "settings search finds the declarations" do
      for term <-
            ~w(bill sbom aibom cyclonedx tlp supplier retention training licence region classification) do
        keys = term |> Search.settings() |> Enum.map(& &1.key)
        assert Enum.any?(keys, &String.starts_with?(&1, "aibom.")), term
      end
    end
  end

  describe "an operator" do
    setup %{conn: conn}, do: signed_in(conn, "operator")

    test "cannot stage declarations", %{conn: conn} do
      case live(conn, ~p"/configure/data") do
        {:ok, view, _html} ->
          refute has_element?(view, "#aibom-document-stage")
          render_submit(view, "aibom_document", %{"document" => %{"org_name" => "Example Org"}})
          assert Settings.value!("aibom.document") == %{}

        {:error, {_redirect, _}} ->
          :ok
      end
    end
  end
end
