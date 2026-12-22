defmodule Ixway.Operator.SystemOneProfilesTest do
  use Ixway.DataCase, async: false

  alias Ixway.Operator.{
    Secret,
    Secrets,
    SecretsCache,
    Setting,
    SettingChange,
    SettingsCache,
    SystemOneProfiles
  }

  alias Ixway.Access, as: CallerAccess
  alias Ixway.Accounts.Scope
  alias Ixway.Operator.{Connections, Settings}
  alias Ixway.Routing.Intelligence.Config
  alias Ixway.RoutingChangesFixtures
  import Ixway.AccountsFixtures

  setup do
    old = :ets.lookup(SettingsCache.table(), Config.setting())

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), Config.setting())
      Enum.each(old, &:ets.insert(SettingsCache.table(), &1))

      for {name, _} <- :ets.tab2list(SecretsCache.table()),
          String.starts_with?(name, "system-one-"),
          do: SecretsCache.delete(name)
    end)

    :ok
  end

  test "checked deletion fences revisions, checks authority and keeps the credential" do
    user = user_fixture(%{role: "operator"})
    scope = Scope.for_user(user)

    params =
      SystemOneProfiles.draft(%{"provider" => "typesafe"}, SystemOneProfiles.defaults())
      |> Map.merge(%{"name" => "delete-judge", "credential_value" => "fixture-delete-key"})

    assert {:ok, profiles} = SystemOneProfiles.save(params, nil)
    reference = profiles["delete-judge"]["credential"]["secret"]
    revision = SystemOneProfiles.revision("delete-judge")

    assert {:error, :stale_revision} =
             SystemOneProfiles.delete_checked(scope, "delete-judge", "stale")

    assert {:error, :forbidden} =
             SystemOneProfiles.delete_checked(
               CallerAccess.scope(%{id: user.id}),
               "delete-judge",
               revision
             )

    assert {:ok, _} = SystemOneProfiles.delete_checked(scope, "delete-judge", revision)
    assert {:error, _} = Config.fetch_current("delete-judge")
    assert {:ok, "fixture-delete-key"} = Secrets.fetch(reference)

    assert {:error, :stale_revision} =
             SystemOneProfiles.delete_checked(scope, "delete-judge", revision)
  end

  test "a routing profile reference prevents deleting its judge" do
    restore = RoutingChangesFixtures.install_topology!()
    on_exit(fn -> RoutingChangesFixtures.restore_topology(restore) end)

    scope =
      Scope.for_user(user_fixture(%{role: "operator"}))

    assert {:ok, _} =
             SystemOneProfiles.save(
               SystemOneProfiles.draft(%{"provider" => "typesafe"}, SystemOneProfiles.defaults())
               |> Map.put("name", "routing-judge"),
               nil
             )

    profile =
      RoutingChangesFixtures.profile("ixway/judged", ["fast"])
      |> Map.put("strategy", %{
        "module" => "Ixway.Gateway.Routing.SystemOne",
        "opts" => %{"profile" => "routing-judge"}
      })

    assert {:ok, _} = Connections.put_profile(%{"profile" => profile}, nil)

    assert {:error, message} =
             SystemOneProfiles.delete_checked(
               scope,
               "routing-judge",
               SystemOneProfiles.revision("routing-judge")
             )

    assert message =~ "ixway/judged"
    assert {:ok, _} = Config.fetch_current("routing-judge")
  end

  test "deletion refuses an extraction reference until it is cleared" do
    scope =
      Scope.for_user(user_fixture(%{role: "operator"}))

    params =
      SystemOneProfiles.draft(%{"provider" => "typesafe"}, SystemOneProfiles.defaults())
      |> Map.put("name", "extraction-judge")

    assert {:ok, _} = SystemOneProfiles.save(params, nil)
    revision = SystemOneProfiles.revision("extraction-judge")
    previous = :ets.lookup(SettingsCache.table(), "extract.decisions")

    on_exit(fn ->
      SettingsCache.delete("extract.decisions")
      Enum.each(previous, &:ets.insert(SettingsCache.table(), &1))
    end)

    assert {:ok, _} =
             Settings.put("extract.decisions", %{
               "enabled" => false,
               "scope" => "all",
               "profile" => "extraction-judge",
               "key_ids" => [],
               "epoch" => "1"
             })

    assert {:error, message} =
             SystemOneProfiles.delete_checked(scope, "extraction-judge", revision)

    assert message =~ "hybrid extraction"
    assert {:ok, _} = Config.fetch("extraction-judge")
  end

  test "credential and configuration commit together, protect deletion and never disclose plaintext" do
    params =
      SystemOneProfiles.draft(%{"provider" => "typesafe"}, SystemOneProfiles.defaults())
      |> Map.merge(%{
        "name" => "fixture-judge",
        "credential_value" => "fixture-private-judge-key"
      })

    assert {:ok, profiles} = SystemOneProfiles.save(params, nil)
    reference = profiles["fixture-judge"]["credential"]["secret"]
    assert {:ok, "fixture-private-judge-key"} = Secrets.fetch(reference)
    refute inspect(Repo.all(Secret)) =~ "fixture-private-judge-key"
    refute inspect(Repo.all(Setting)) =~ "fixture-private-judge-key"
    refute inspect(Repo.all(SettingChange)) =~ "fixture-private-judge-key"
    assert {:error, _} = Secrets.delete(reference, nil, "test")
    assert {:error, _} = SystemOneProfiles.save(params, nil)
    assert map_size(Config.profiles()) == 1
  end

  test "invalid configuration cannot leave a stored key" do
    params =
      SystemOneProfiles.draft(%{"provider" => "typesafe"}, SystemOneProfiles.defaults())
      |> Map.merge(%{
        "name" => "invalid",
        "model" => "jev-latest",
        "credential_value" => "fixture-private-judge-key"
      })

    assert {:error, _} = SystemOneProfiles.save(params, nil)
    assert Repo.aggregate(Secret, :count) == 0
    assert Repo.aggregate(Setting, :count) == 0
  end

  test "Cloudflare drafts retain policy edits, clear provider defaults and never echo credentials" do
    previous =
      SystemOneProfiles.draft(%{"provider" => "typesafe"}, SystemOneProfiles.defaults())
      |> Map.put("threshold", "0.95")

    draft =
      SystemOneProfiles.draft(
        %{"provider" => "cloudflare", "credential_value" => "private-fixture"},
        previous
      )

    assert draft["model"] == "clef"
    assert draft["threshold"] == "0.95"
    refute Map.has_key?(draft, "credential_value")

    account = String.duplicate("c", 32)
    draft = SystemOneProfiles.draft(%{"account_id" => " #{account} "}, draft)
    assert draft["base_url"] == "https://api.cloudflare.com/client/v4/accounts/#{account}/ai"
    cleared = SystemOneProfiles.draft(%{"account_id" => ""}, draft)
    assert cleared["base_url"] == ""

    assert {:error, {:validation, %{"base_url" => _}}} =
             SystemOneProfiles.save(Map.put(cleared, "name", "cleared"), nil)

    assert Repo.aggregate(Setting, :count) == 0

    jev = SystemOneProfiles.draft(%{"provider" => "typesafe"}, draft)
    assert jev["model"] == "jev-1.13.0"
    assert jev["base_url"] == "https://api.typesafe.ai"
    assert jev["credential_name"] == "JEV_API_KEY"
    assert jev["threshold"] == "0.95"
  end

  test "field errors cover invalid profile values without returning submitted secrets" do
    invalid = %{
      "provider" => "unsupported",
      "model" => "latest-preview",
      "base_url" => "bad-url",
      "residency" => "unknown",
      "credential" => %{"env" => "fixture-secret-bad-env"},
      "threshold" => 0.5,
      "answer_threshold" => 2,
      "epoch" => "",
      "sample_rate" => 2,
      "timeout_ms" => 0,
      "max_request_bytes" => 0,
      "max_age_ms" => 0,
      "max_queue_age_ms" => 0,
      "max_concurrent" => 0,
      "calls_per_minute" => 0,
      "failure_limit" => 0,
      "reservation_usd" => "0",
      "daily_budget_usd" => "-1",
      "cards" => %{},
      "rates" => %{"input" => "1"},
      "api_key_ids" => ["bad-id"],
      "api_enabled" => "true",
      "enabled" => "true",
      "unexpected" => "bad"
    }

    fields = %{
      "credential" => "credential_name",
      "cards" => "cards_json",
      "rates" => "input_rate",
      "api_enabled" => "api_key_ids",
      "unexpected" => "profile"
    }

    for {field, value} <- invalid do
      assert {:error, :invalid_profile} = Config.profile(%{field => value})
      errors = Config.validation_errors(%{field => value})
      assert Map.has_key?(errors, fields[field] || field), "Missing field error for #{field}"
      refute inspect(errors) =~ "fixture-secret-bad-env"
    end
  end

  describe "imported model cards" do
    test "draft seeding uses only selected targets, preserves overrides and discloses missing cards" do
      explicit = %{
        "backend" => "one",
        "model" => "a/b",
        "description" => "Operator's exact text."
      }

      other = %{"backend" => "unrelated", "model" => "x", "description" => "Keep this card too."}

      draft =
        SystemOneProfiles.draft(%{"provider" => "typesafe"}, SystemOneProfiles.defaults())
        |> Map.merge(%{
          "name" => "unsaved-name",
          "threshold" => "0.95",
          "credential_value" => "not-returned",
          "cards_json" => Jason.encode!([other, explicit])
        })

      assert {:ok, seeded, %{added: 1, missing: [missing]}} =
               SystemOneProfiles.import_model_cards(draft, "ixway/imported", card_topology())

      assert missing == %{"backend" => "one", "model" => "missing"}
      assert [^other, ^explicit, imported] = Jason.decode!(seeded["cards_json"])
      assert imported == Map.merge(model_card("two"), %{"backend" => "two", "model" => "a/b"})
      assert seeded["name"] == "unsaved-name"
      assert seeded["threshold"] == "0.95"
      refute Map.has_key?(seeded, "credential_value")
      assert Repo.aggregate(Setting, :count) == 0

      assert {:ok, repeated, %{added: 0, missing: [^missing]}} =
               SystemOneProfiles.import_model_cards(seeded, "ixway/imported", card_topology())

      assert repeated == seeded
    end

    test "missing or cleared imports never fall through to the current catalogue" do
      document = %{
        "intents" => [
          %{
            "name" => "ixway/imported",
            "targets" => [%{"backend" => "nvidia", "model" => "openai/gpt-oss-20b"}]
          }
        ],
        "model_cards" => [
          %{"backend" => "nvidia", "model" => "openai/gpt-oss-20b", "card" => nil}
        ]
      }

      assert {:ok, draft, %{added: 0, missing: [_]}} =
               SystemOneProfiles.import_model_cards(
                 SystemOneProfiles.draft(
                   %{"provider" => "typesafe"},
                   SystemOneProfiles.defaults()
                 ),
                 "ixway/imported",
                 document
               )

      assert draft["cards_json"] == "[]"
    end

    test "malformed, duplicate, overfull and invalid draft cards are refused without discarding them" do
      card = %{"backend" => "b", "model" => "m", "description" => "manual"}

      for value <- [
            "{",
            "{}",
            "null",
            42,
            Jason.encode!([card, card]),
            Jason.encode!([Map.put(card, "description", "")])
          ] do
        draft =
          Map.put(
            SystemOneProfiles.draft(%{"provider" => "typesafe"}, SystemOneProfiles.defaults()),
            "cards_json",
            value
          )

        assert {:error, {:validation, %{"cards_json" => _}}} =
                 SystemOneProfiles.import_model_cards(draft, "ixway/imported", card_topology())
      end

      full = for n <- 1..32, do: Map.put(card, "model", "manual-#{n}")

      draft =
        Map.put(
          SystemOneProfiles.draft(%{"provider" => "typesafe"}, SystemOneProfiles.defaults()),
          "cards_json",
          Jason.encode!(full)
        )

      assert {:error, {:validation, %{"cards_json" => _}}} =
               SystemOneProfiles.import_model_cards(draft, "ixway/imported", card_topology())

      assert Repo.aggregate(Setting, :count) == 0
    end

    test "unknown routes, wildcard targets and invalid imported cards are refused" do
      draft = SystemOneProfiles.draft(%{"provider" => "typesafe"}, SystemOneProfiles.defaults())
      document = card_topology()

      assert {:error, {:validation, %{"cards_json" => _}}} =
               SystemOneProfiles.import_model_cards(draft, "ixway/absent", document)

      wildcard =
        put_in(document, ["intents", Access.at(0), "targets", Access.at(0), "model"], "*")

      assert {:error, {:validation, %{"cards_json" => _}}} =
               SystemOneProfiles.import_model_cards(draft, "ixway/imported", wildcard)

      invalid =
        put_in(document, ["model_cards", Access.at(0), "card", "description"], "")

      assert {:error, {:validation, %{"cards_json" => _}}} =
               SystemOneProfiles.import_model_cards(draft, "ixway/imported", invalid)
    end
  end

  defp model_card(description),
    do: %{
      "description" => description,
      "evidence_ref" => "llmdb:fixture:#{description}",
      "revision" => "sha256:fixture-#{description}"
    }

  defp card_topology do
    %{
      "intents" => [
        %{
          "name" => "ixway/imported",
          "targets" => [
            %{"backend" => "one", "model" => "a/b"},
            %{"backend" => "two", "model" => "a/b"},
            %{"backend" => "one", "model" => "missing"},
            %{"backend" => "two", "model" => "a/b"}
          ]
        }
      ],
      "model_cards" => [
        %{"backend" => "one", "model" => "a/b", "card" => model_card("one")},
        %{"backend" => "two", "model" => "a/b", "card" => model_card("two")},
        %{"backend" => "three", "model" => "a/b", "card" => model_card("not-selected")}
      ]
    }
  end
end
