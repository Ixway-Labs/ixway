defmodule Ixway.Security.CredentialEnvTest do
  # Mutates process environment variables, which are global.
  use ExUnit.Case, async: false

  alias Ixway.Security.CredentialEnv

  @reserved ~w(
    SECRET_KEY_BASE DATABASE_URL QUERY_DATABASE_URL RELEASE_COOKIE RELEASE_NODE PGPASSWORD IXWAY_COMPOSE_DB_PASSWORD
    MAILER_API_KEY IXWAY_ENCRYPTION_KEYS IXWAY_ENCRYPTION_CURRENT_KEY IXWAY_ENCRYPTION_LEGACY_ROOTS
    IXWAY_ADMIN_TOKEN IXWAY_METRICS_SCRAPE_TOKEN IXWAY_OIDC_CLIENT_SECRET IXWAY_MCP_TOKEN
    IXWAY_EXTRACT_API_KEY IXWAY_EXTRACTION_KEY IXWAY_CLASSIFICATION_KEY IXWAY_MANAGED_SETTINGS
    IXWAY_CLAUDE_SUBSCRIPTION_MODELS IXWAY_CLAUDE_SUBSCRIPTION_RAW_CAPTURE
    IXWAY_TRACE_EXPORT_BEARER_TOKEN IXWAY_BILLING_GRANTS IXWAY_API_KEY IXWAY_OPERATIONAL_LOGS_ENDPOINT
    IXWAY_FEEDBACK_URL
  )

  # Names the runtime reads that carry no secret. Anything else under IXWAY_
  # that `priv/runtime.exs` reads must be reserved, so a new runtime variable
  # cannot be left reachable as an outbound credential by omission.
  @runtime_non_secret ~w(
    IXWAY_CATALOGUE_UPDATES
    IXWAY_SHAPING IXWAY_PLACEMENT_GENERATION IXWAY_DRAIN_TIMEOUT_MS IXWAY_TRANSLATION_POOL_SIZE
    IXWAY_TRANSLATION_POOL_COUNT IXWAY_TOKENIZER IXWAY_TOKENIZER_REPO IXWAY_TOKENIZER_REVISION
    IXWAY_TOKENIZER_FILE IXWAY_TOKENIZER_CACHE_DIR IXWAY_SESSION_SETTLE_SECONDS
    IXWAY_DEFAULT_CONCURRENCY IXWAY_INFERENCE_BATCH_CONCURRENCY IXWAY_OBSERVE_WRITE_CONCURRENCY
    IXWAY_DERIVE_BATCH_SIZE IXWAY_DERIVE_INPUT_BATCH_SIZE IXWAY_PUBLIC_URL
    IXWAY_SOURCE_URL IXWAY_SOURCE_REVISION IXWAY_STORED_RESPONSE_MAX_IDS
    IXWAY_STORED_RESPONSE_WINDOW_DAYS
  )

  test "names Ixway owns are refused, in any case" do
    for name <- @reserved do
      assert CredentialEnv.reserved?(name), name
      assert {:error, :reserved} = CredentialEnv.validate(name)
      refute CredentialEnv.allowed?(name)
      assert CredentialEnv.reserved?(String.downcase(name))
    end
  end

  test "customer-chosen names, including documented IXWAY_ examples, stay usable" do
    for name <-
          ~w(OPENAI_API_KEY ANTHROPIC_API_KEY CLOUDFLARE_API_TOKEN AWS_SECRET_ACCESS_KEY
             IXWAY_TARIFF_FEED_TOKEN IXWAY_FINOPS_WEBHOOK_SECRET NVIDIA_API_KEY) do
      assert :ok = CredentialEnv.validate(name)
      assert CredentialEnv.allowed?(name)
    end
  end

  test "malformed names are invalid, not reserved" do
    for name <- ["", "1BAD", "has space", "a-b", String.duplicate("A", 129), nil, 5] do
      assert {:error, :invalid} = CredentialEnv.validate(name)
    end
  end

  test "fetch refuses a reserved name even when the variable is set" do
    System.put_env("IXWAY_CRED_ENV_TEST_#{System.pid()}", "value-a")
    on_exit(fn -> System.delete_env("IXWAY_CRED_ENV_TEST_#{System.pid()}") end)

    assert {:ok, "value-a"} = CredentialEnv.fetch("IXWAY_CRED_ENV_TEST_#{System.pid()}")
    assert :error = CredentialEnv.fetch("IXWAY_CRED_ENV_TEST_UNSET_#{System.pid()}")

    # PATH is always set; a reserved name must never resolve whatever it holds.
    assert {:ok, _} = CredentialEnv.fetch("PATH")
    previous = System.get_env("RELEASE_COOKIE")
    System.put_env("RELEASE_COOKIE", "cookie-secret")

    on_exit(fn ->
      if previous,
        do: System.put_env("RELEASE_COOKIE", previous),
        else: System.delete_env("RELEASE_COOKIE")
    end)

    assert :error = CredentialEnv.fetch("RELEASE_COOKIE")
    assert :error = CredentialEnv.fetch(nil)
  end

  test "the operational log destination cannot resolve as an outbound credential" do
    name = "IXWAY_OPERATIONAL_LOGS_ENDPOINT"
    previous = System.get_env(name)
    System.put_env(name, "https://logs.example.test/collector")

    on_exit(fn ->
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end)

    assert :error = CredentialEnv.fetch(name)
  end

  test "fetch is total: names System.get_env would raise on are an error" do
    for name <- ["A=B", "NUL" <> <<0>>, "", "=", :atom, 5, ["A"]] do
      assert :error = CredentialEnv.fetch(name)
    end
  end

  test "every IXWAY_ variable the runtime reads is reserved unless known to carry no secret" do
    source = File.read!("priv/runtime.exs")

    uncovered =
      ~r/IXWAY_[A-Z0-9_]+/
      |> Regex.scan(source)
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.reject(&(CredentialEnv.reserved?(&1) or &1 in @runtime_non_secret))

    assert uncovered == []
  end

  test "the refusal names the variable and never a value" do
    assert CredentialEnv.message("SECRET_KEY_BASE", :reserved) =~ "SECRET_KEY_BASE"
    assert CredentialEnv.message("x", :invalid) =~ "letters, digits and underscores"
  end
end
