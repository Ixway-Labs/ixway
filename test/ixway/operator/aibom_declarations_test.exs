defmodule Ixway.Operator.AIBOMDeclarationsTest do
  @moduledoc """
  The bill of materials' declarations (ADR-0297): the validator's closed
  shapes and bounds, the refusals that keep a person, a credential or a
  future date out, and the settings path that writes them under
  `configure_privacy` with compare-and-swap and a change row.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.Backend

  alias Ixway.Operator.{
    AIBOMDeclarations,
    SettingChange,
    SettingPresentation,
    Settings,
    SettingsCache
  }

  @document %{
    "organization" => %{"name" => "Example Org", "url" => "https://example.org"},
    "subject" => %{
      "name" => "Support assistant",
      "version" => "2026.11",
      "intended_use" => "Answer customer questions about orders.",
      "description" => "The support team's assistant."
    },
    "default_tlp" => "GREEN",
    "applications" => %{
      "billing-bot" => %{
        "supplier" => %{"name" => "Example Org"},
        "licence" => %{"name" => "Proprietary"},
        "evidence" => %{"ref" => "DOC-17", "as_of" => "2026-10-01"}
      }
    }
  }

  @suppliers %{
    "anthropic" => %{
      "region" => %{"value" => "us-east-1", "evidence" => %{"as_of" => "2026-09-01"}},
      "retention" => %{
        "summary" => "Inputs and outputs deleted after 30 days",
        "days" => 30,
        "evidence" => %{"ref" => "https://example.com/terms#retention", "as_of" => "2026-09-01"}
      },
      "training_use" => %{"value" => "no_training", "note" => "Commercial terms"},
      "classification" => %{"value" => "confidential"},
      "terms" => %{
        "name" => "Commercial Terms of Service",
        "url" => "https://example.com/terms",
        "models" => %{"claude-sonnet-5" => %{"name" => "Model licence"}}
      },
      "bound" => %{"provider" => "anthropic", "endpoint" => "https://api.anthropic.com"}
    },
    "ollama-local" => %{"supplier" => %{"name" => "Example Org infrastructure team"}}
  }

  defp check(kind, value), do: AIBOMDeclarations.validate({kind, value})

  describe "validate/1" do
    test "accepts every field of both documents" do
      assert {:ok, @document} = check(:document, @document)
      assert {:ok, @suppliers} = check(:suppliers, @suppliers)
      assert {:ok, %{}} = check(:document, %{})
    end

    test "refuses anything shaped like an email address, anywhere" do
      for doc <- [
            put_in(@document, ["organization", "name"], "Jane Roe <jane@example.org>"),
            put_in(@document, ["subject", "description"], "Ask ops@example.org"),
            Map.put(@document, "applications", %{
              "me@example.org" => %{"licence" => %{"name" => "x"}}
            })
          ] do
        assert {:error, message} = check(:document, doc)
        assert message =~ "email address"
      end

      assert {:error, _} =
               check(
                 :suppliers,
                 put_in(@suppliers, ["anthropic", "training_use", "note"], "a@b.example")
               )
    end

    test "refuses unknown fields, bad enums, regions, days and blank text" do
      cases = [
        {:document, Map.put(@document, "author", %{"name" => "Jane Roe"}), "author"},
        {:document, Map.put(@document, "default_tlp", "WHITE"), "default_tlp"},
        {:document, put_in(@document, ["subject", "name"], "  "), "blank"},
        {:document, Map.put(@document, "subject", %{"version" => "1"}),
         "subject.name is required"},
        {:suppliers, put_in(@suppliers, ["anthropic", "region", "value"], "US East"), "region"},
        {:suppliers, put_in(@suppliers, ["anthropic", "training_use", "value"], "never"),
         "one of"},
        {:suppliers, put_in(@suppliers, ["anthropic", "retention", "days"], -1), "days"},
        {:suppliers, put_in(@suppliers, ["anthropic", "retention", "days"], "30"), "days"},
        {:suppliers, %{"anthropic" => %{"bound" => %{"provider" => "anthropic"}}},
         "at least one"},
        {:suppliers, %{"anthropic" => "terms"}, "must be an object"},
        {:suppliers,
         put_in(@suppliers, ["anthropic", "terms", "name"], String.duplicate("x", 201)),
         "200 bytes"}
      ]

      for {kind, value, words} <- cases do
        assert {:error, message} = check(kind, value), inspect(value)
        assert message =~ words, message
      end
    end

    test "evidence is an https URL without credentials or a document id, dated no later than today" do
      ok = ["https://example.com/a?page=2", "DOC-17", "contracts/2026/msa.pdf#s4"]

      for ref <- ok do
        doc = put_in(@suppliers, ["anthropic", "region", "evidence"], %{"ref" => ref})
        assert {:ok, _} = check(:suppliers, doc), ref
      end

      refused = [
        "http://example.com/terms",
        "https://user:pass@example.com/terms",
        "https://example.com/terms?api_key=sk-123",
        "https://example.com/terms?X-Amz-Signature=abc",
        "ftp://example.com/terms",
        "javascript:alert(1)"
      ]

      for ref <- refused do
        doc = put_in(@suppliers, ["anthropic", "region", "evidence"], %{"ref" => ref})
        assert {:error, message} = check(:suppliers, doc), ref
        # User information reads as an address before the URL rule sees it.
        assert message =~ "evidence.ref" or message =~ "email address", message
      end

      tomorrow = Date.utc_today() |> Date.add(1) |> Date.to_iso8601()

      for as_of <- [tomorrow, "30/11/2026", "2026-13-01"] do
        doc = put_in(@suppliers, ["anthropic", "region", "evidence"], %{"as_of" => as_of})
        assert {:error, message} = check(:suppliers, doc), as_of
        assert message =~ "as_of"
      end

      assert {:error, _} =
               check(:suppliers, put_in(@suppliers, ["anthropic", "region", "evidence"], %{}))

      assert {:error, _} =
               check(
                 :document,
                 put_in(@document, ["organization", "url"], "https://a:b@example.org")
               )
    end

    test "staleness is twelve months" do
      at = ~U[2026-11-30 12:00:00Z]
      refute AIBOMDeclarations.stale?(~D[2025-11-30], at)
      assert AIBOMDeclarations.stale?(~D[2025-11-29], at)
      refute AIBOMDeclarations.stale?(nil, at)
    end

    test "binds a declaration to the backend's provider and endpoint origin" do
      backend = %Backend{
        id: "x",
        provider: :anthropic,
        base_url: "https://svc:secret@api.anthropic.com/v1?k=v"
      }

      assert AIBOMDeclarations.bound(backend) == %{
               "provider" => "anthropic",
               "endpoint" => "https://api.anthropic.com"
             }

      assert AIBOMDeclarations.bound(nil) == nil
    end
  end

  describe "the settings" do
    setup do
      on_exit(fn ->
        for key <- ~w(aibom.document aibom.suppliers),
            do: SettingsCache.delete(key)
      end)

      owner = user_fixture(%{role: "owner"})
      security = user_fixture(%{role: "security_admin"})
      operator = user_fixture(%{role: "operator"})
      %{owner: owner, security: security, operator: operator}
    end

    defp scope_for(user), do: Scope.for_user(user)

    test "are written under configure_privacy: a security admin may, an operator may not", ctx do
      assert Settings.authority("aibom.document") == :configure_privacy
      assert Settings.authority("aibom.suppliers") == :configure_privacy

      revision = Settings.revision("aibom.suppliers")

      assert {:error, _refused} =
               Settings.put_checked(
                 scope_for(ctx.operator),
                 "aibom.suppliers",
                 @suppliers,
                 revision
               )

      assert Settings.value!("aibom.suppliers") == %{}

      assert {:ok, %{value: @suppliers}} =
               Settings.put_checked(
                 scope_for(ctx.security),
                 "aibom.suppliers",
                 @suppliers,
                 revision
               )

      assert [%SettingChange{setting_key: "aibom.suppliers"} | _] =
               Repo.all(
                 from c in SettingChange,
                   where: c.setting_key == "aibom.suppliers",
                   order_by: [desc: c.inserted_at]
               )
    end

    test "a stale revision is refused", ctx do
      revision = Settings.revision("aibom.document")
      scope = scope_for(ctx.owner)
      assert {:ok, _} = Settings.put_checked(scope, "aibom.document", @document, revision)

      assert {:error, :stale_revision} =
               Settings.put_checked(scope, "aibom.document", %{}, revision)

      assert Settings.value!("aibom.document") == @document
    end

    test "an invalid document is refused with the field at fault", ctx do
      revision = Settings.revision("aibom.document")
      bad = put_in(@document, ["organization", "name"], "jane@example.org")

      assert {:error, message} =
               Settings.put_checked(scope_for(ctx.owner), "aibom.document", bad, revision)

      assert message =~ "email"
    end

    test "are customer settings, edited only by their own editor and never applied on write" do
      assert Ixway.ManagedPolicy.setting_owner("aibom.document") == :customer
      assert Ixway.ManagedPolicy.setting_owner("aibom.suppliers") == :customer

      for key <- ["aibom.document", "aibom.suppliers"] do
        %{area: "data", tab: nil, search_terms: terms} =
          SettingPresentation.fetch!(key)

        for word <- ~w(sbom aibom cyclonedx), do: assert(terms =~ word)
      end
    end
  end

  defp user_fixture(attrs) do
    Ixway.AccountsFixtures.user_fixture(attrs)
  end
end
