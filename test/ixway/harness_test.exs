defmodule Ixway.HarnessTest do
  use Ixway.DataCase, async: false

  alias Ixway.Execution
  alias Ixway.Execution.{Credential, Project}
  alias Ixway.Gateway.{Key, Keys, ProfileAccess, Registry}
  alias Ixway.Harness

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "harness-test",
          dialect: :anthropic,
          engine: :ollama,
          base_url: "http://127.0.0.1:11434",
          auth: :none,
          models: ["harness-model"],
          priority: 10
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

  test "mints distinct model and telemetry authorities and stores only their hashes" do
    assert {:ok, bundle} = Harness.create_bundle(valid_attrs("paired"))

    assert bundle.model_key.name == "paired-model"
    assert bundle.telemetry_credential.name == "paired-telemetry"
    assert bundle.telemetry_credential.scopes == ["traces", "annotations"]
    assert String.starts_with?(bundle.model_token, "ixk_")
    assert String.starts_with?(bundle.telemetry_token, "ixt_")
    refute bundle.model_token == bundle.telemetry_token

    assert bundle.model_key.key_hash == Keys.hash_token(bundle.model_token)
    assert bundle.telemetry_credential.token_hash == Keys.hash_token(bundle.telemetry_token)
    assert {:ok, %Key{id: model_key_id}} = Keys.authenticate(bundle.model_token)
    assert model_key_id == bundle.model_key.id

    project = Repo.get!(Project, Project.default_id())

    assert {:ok, %Credential{id: telemetry_id}, ^project} =
             Execution.authenticate(bundle.telemetry_token, "traces")

    assert telemetry_id == bundle.telemetry_credential.id
    assert Execution.authenticate(bundle.telemetry_token, "annotations") != :error
    assert Keys.authenticate(bundle.telemetry_token) == :error
    assert Execution.authenticate(bundle.model_token, "traces") == :error
  end

  test "selecting a profile mints a default scoped to that profile" do
    config = Application.get_env(:ixway, Ixway.Gateway)

    intent = %{
      name: "ixway/harness",
      capability: :standard,
      targets: [%{backend: "harness-test", model: "harness-model"}]
    }

    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(config, :intents, [intent]))
    Registry.reload()

    assert {:ok, bundle} = Harness.create_bundle(%{valid_attrs("managed") | model: intent.name})
    assert bundle.model_key.default_intent == intent.name
    assert bundle.model_key.allowed_intents == [intent.name]
    assert {:ok, key} = Keys.authenticate(bundle.model_token)

    assert ProfileAccess.authorize(key, %{intent: nil}) ==
             {:error, :profile_forbidden}

    assert {:error, {:model_key, _changeset}} =
             Harness.create_bundle(
               Map.merge(valid_attrs("invalid-scope"), %{model: intent.name, allowed_intents: []})
             )

    refute Repo.exists?(from k in Key, where: k.name == "invalid-scope-model")
  end

  test "generates dialect-correct model configuration and OTLP telemetry configuration" do
    assert {:ok, bundle} =
             Harness.create_bundle(%{
               valid_attrs("configuration")
               | dialect: "responses",
                 base_url: "https://ixway.example/v1/"
             })

    responses = bundle.configuration["responses"]
    telemetry = bundle.configuration["telemetry"]

    assert responses =~ ~s(base_url = "https://ixway.example/v1")
    assert responses =~ ~s(env_key = "IXWAY_API_KEY")
    assert responses =~ ~s(wire_api = "responses")
    assert responses =~ "requires_openai_auth = false"
    assert responses =~ bundle.model_token
    assert telemetry =~ "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT='https://ixway.example/v1/traces'"
    assert telemetry =~ "x-ixway-telemetry-key=#{bundle.telemetry_token}"

    # Codex ignores OTEL_EXPORTER_OTLP_*: it is told in its own config (ADR-0286).
    codex = bundle.configuration["codex_telemetry"]
    assert codex =~ "[otel]"
    assert codex =~ "log_user_prompt = false"
    assert codex =~ ~s(endpoint = "https://ixway.example/v1/logs")
    assert codex =~ ~s(endpoint = "https://ixway.example/v1/traces")
    assert codex =~ ~s("x-ixway-telemetry-key" = "#{bundle.telemetry_token}")
    assert codex =~ "trace_exporter = { otlp-http = {"
  end

  test "Claude Code gets a user settings env block that turns its traces on" do
    assert {:ok, bundle} =
             Harness.create_bundle(%{
               valid_attrs("claude-code-telemetry")
               | base_url: "https://ixway.example/v1/"
             })

    assert bundle.dialect == "anthropic"
    assert Harness.telemetry_key(bundle.dialect) == "claude_code_telemetry"

    block = bundle.configuration["claude_code_telemetry"]
    assert %{"env" => env} = Jason.decode!(block)

    assert env == %{
             "CLAUDE_CODE_ENABLE_TELEMETRY" => "1",
             "CLAUDE_CODE_ENHANCED_TELEMETRY_BETA" => "1",
             "CLAUDE_CODE_PROPAGATE_TRACEPARENT" => "1",
             "OTEL_TRACES_EXPORTER" => "otlp",
             "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT" => "https://ixway.example/v1/traces",
             "OTEL_EXPORTER_OTLP_TRACES_PROTOCOL" => "http/protobuf",
             "OTEL_EXPORTER_OTLP_TRACES_HEADERS" =>
               "x-ixway-telemetry-key=#{bundle.telemetry_token}"
           }

    # Variables Claude Code never reads, and shell syntax it cannot place.
    refute block =~ "IXWAY_TELEMETRY_"
    refute block =~ "export "
    assert Harness.claude_code_telemetry_placement() =~ "~/.claude/settings.json"
    assert Harness.claude_code_telemetry_placement() =~ "repository's .claude/settings.json"
  end

  test "Codex and OpenAI-compatible telemetry output is unchanged" do
    assert Harness.telemetry_key("responses") == "telemetry"
    assert Harness.telemetry_key("openai_chat") == "telemetry"

    assert Harness.codex_telemetry("https://ixway.example", "ixt_token") == """
           # ~/.codex/config.toml
           [otel]
           log_user_prompt = false
           exporter = { otlp-http = { endpoint = "https://ixway.example/v1/logs", protocol = "binary", headers = { "x-ixway-telemetry-key" = "ixt_token" } } }
           trace_exporter = { otlp-http = { endpoint = "https://ixway.example/v1/traces", protocol = "binary", headers = { "x-ixway-telemetry-key" = "ixt_token" } } }
           """

    assert {:ok, bundle} =
             Harness.create_bundle(%{
               valid_attrs("generic-telemetry")
               | dialect: "responses",
                 base_url: "https://ixway.example/v1/"
             })

    assert bundle.configuration["telemetry"] == """
           export IXWAY_TELEMETRY_ENDPOINT='https://ixway.example'
           export IXWAY_TELEMETRY_KEY='#{bundle.telemetry_token}'
           export OTEL_EXPORTER_OTLP_TRACES_ENDPOINT='https://ixway.example/v1/traces'
           export OTEL_EXPORTER_OTLP_HEADERS='x-ixway-telemetry-key=#{bundle.telemetry_token}'
           """
  end

  test "a harness with its own login gets a plain key and the bring-your-own-login recipe" do
    assert {:ok, bundle} =
             Harness.create_bundle(
               %{
                 valid_attrs("own-login")
                 | dialect: "responses",
                   model: nil
               }
               |> Map.put(:login, "client")
             )

    assert bundle.login == :client
    assert bundle.model == nil
    assert bundle.model_key.allowed_intents == nil
    assert bundle.model_key.default_intent == nil

    responses = bundle.configuration["responses"]
    assert responses =~ "requires_openai_auth = true"
    assert responses =~ ~s(env_http_headers = { "x-ixway-key" = "IXWAY_API_KEY" })
    assert responses =~ "export IXWAY_API_KEY='#{bundle.model_token}'"
    refute responses =~ "env_key"
    refute responses =~ ~r/^model = /m
  end

  test "every generated configuration reads the key from one environment variable" do
    configuration =
      Harness.key_configuration(%{base_url: "https://ixway.example", token: "ixk_same"})

    assert Harness.key_env() == "IXWAY_API_KEY"
    assert configuration["openai_chat"] =~ "export IXWAY_API_KEY='ixk_same'"
    assert configuration["openai_chat"] =~ ~s(export OPENAI_API_KEY="$IXWAY_API_KEY")
    assert configuration["responses"] =~ ~s(env_key = "IXWAY_API_KEY")
    assert configuration["anthropic"] =~ "export IXWAY_API_KEY='ixk_same'"

    assert configuration["anthropic"] =~
             ~s(export ANTHROPIC_CUSTOM_HEADERS="x-ixway-key: $IXWAY_API_KEY")

    refute configuration["anthropic"] =~ "x-ixway-key: ixk_same"
    refute configuration["anthropic"] =~ "ANTHROPIC_MODEL"
    assert configuration["anthropic"] =~ ~s(export ANTHROPIC_AUTH_TOKEN="$IXWAY_API_KEY")

    client =
      Harness.key_configuration(%{
        base_url: "https://ixway.example",
        token: "ixk_same",
        login: :client
      })

    refute client["anthropic"] =~ "ANTHROPIC_AUTH_TOKEN"

    for dialect <- ~w(anthropic openai_chat responses) do
      assert configuration[dialect] =~ "export IXWAY_API_KEY='ixk_same'\n"
      assert client[dialect] =~ "export IXWAY_API_KEY='ixk_same'\n"
    end
  end

  test "the shell lines of every generated configuration parse as shell" do
    bash = System.find_executable("bash") || flunk("bash is needed to check the snippets")

    for login <- [:gateway, :client] do
      configuration =
        Harness.key_configuration(%{
          base_url: "https://ixway.example",
          token: "ixk_quote'd",
          model: "a model",
          login: login
        })

      for dialect <- ~w(anthropic openai_chat) do
        assert {_out, 0} =
                 System.cmd(bash, ["-n", "-c", configuration[dialect]], stderr_to_stdout: true)
      end
    end
  end

  test "an unknown sign-in arrangement is refused before creating either row" do
    assert {:error, {:invalid, :login, _message}} =
             Harness.create_bundle(Map.put(valid_attrs("odd-login"), :login, "sometimes"))

    refute Repo.exists?(from k in Key, where: k.name == "odd-login-model")
  end

  test "rolls the model key back and never publishes it when telemetry insertion fails" do
    {:ok, _existing, _token} =
      Execution.create_credential(Project.default_id(), %{name: "atomic-telemetry"})

    assert {:error, {:telemetry_credential, %Ecto.Changeset{}}} =
             Harness.create_bundle(valid_attrs("atomic"))

    refute Repo.exists?(from k in Key, where: k.name == "atomic-model")

    refute Enum.any?(:ets.tab2list(Keys.table()), fn {_hash, key} ->
             key.name == "atomic-model"
           end)
  end

  test "rejects an unadvertised model and unsafe URL before creating either row" do
    assert {:error, {:invalid, :model, _message}} =
             Harness.create_bundle(%{valid_attrs("wrong-model") | model: "not-advertised"})

    assert {:error, {:invalid, :base_url, _message}} =
             Harness.create_bundle(%{
               valid_attrs("unsafe-url")
               | base_url: "https://user:secret@ixway.example/?token=leak"
             })

    refute Repo.exists?(from k in Key, where: k.name in ["wrong-model-model", "unsafe-url-model"])

    refute Repo.exists?(
             from c in Credential,
               where: c.name in ["wrong-model-telemetry", "unsafe-url-telemetry"]
           )
  end

  defp valid_attrs(name) do
    %{
      name: name,
      project_id: Project.default_id(),
      dialect: "anthropic",
      model: "harness-model",
      base_url: "https://ixway.example"
    }
  end
end
