defmodule Ixway.Harness do
  @moduledoc """
  Transactional bootstrap for an agent harness.

  One bootstrap creates two deliberately separate authorities: an `ixk_`
  virtual key may spend against model providers, while an `ixt_` telemetry
  credential may only submit execution traces and annotations. Their
  plaintext values are returned once and are never stored.

  The model key is published into request-path ETS only after the database
  transaction commits. A duplicate telemetry credential therefore cannot
  leave a rolled-back model key usable on the current node.

  ## Who signs in to the provider

  A bundle is minted for one of two sign-in arrangements (`login`):

    * `"gateway"` (the default) — this gateway holds the provider key. The
      model must be one `available_models/4` advertises for the new key's
      owner, because only those are usable with that Ixway key alone.
    * `"client"` — the harness keeps its own login (a Claude subscription, a
      ChatGPT-signed-in Codex, an SDK's own API key) and sends the Ixway key
      beside it. No model is chosen here: the harness keeps choosing its own,
      and the key is an ordinary unrestricted proxy key. This is the
      README's bring-your-own-login recipe, and it is what client-passthrough
      backends need; the catalogue keeps excluding their models from the
      `"gateway"` arrangement, because they are not usable without the
      client's credential.

  `key_configuration/1` renders the copy-ready lines for either arrangement
  and for a key minted anywhere else (Settings mints plain keys), so every
  surface names the same environment variable, `IXWAY_API_KEY`.
  """

  alias Ixway.{Access, Execution}
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Keys, ModelCatalog}
  alias Ixway.Org
  alias Ixway.Repo

  @name_pattern ~r/^[A-Za-z0-9][A-Za-z0-9._-]*$/
  @key_env "IXWAY_API_KEY"

  @type login :: :gateway | :client

  @type key_configuration_opts :: %{
          required(:base_url) => String.t(),
          required(:token) => String.t(),
          optional(:model) => String.t() | nil,
          optional(:login) => login()
        }

  @type bundle :: %{
          name: String.t(),
          project: Project.t(),
          dialect: String.t(),
          login: login(),
          model: String.t() | nil,
          base_url: String.t(),
          model_key: Ixway.Gateway.Key.t(),
          model_token: String.t(),
          telemetry_credential: Ixway.Execution.Credential.t(),
          telemetry_token: String.t(),
          configuration: map()
        }

  @type unconfigured_bundle :: %{
          name: String.t(),
          project: Project.t(),
          dialect: String.t(),
          login: login(),
          model: String.t() | nil,
          base_url: String.t(),
          model_key: Ixway.Gateway.Key.t(),
          model_token: String.t(),
          telemetry_credential: Ixway.Execution.Credential.t(),
          telemetry_token: String.t()
        }

  @type error ::
          {:invalid, field :: atom(), message :: String.t()}
          | {:model_key | :telemetry_credential, Ecto.Changeset.t()}

  @doc "Creates an atomic, least-privilege harness credential bundle."
  @spec create_bundle(attrs :: map()) :: {:ok, bundle()} | {:error, error()}
  def create_bundle(attrs), do: create_bundle(nil, attrs)

  @doc """
  Creates a personal or approved service bundle under current project authority.

  `limits` sets the model key's `:budget_usd`, `:budget_window`,
  `:expires_at` and `:raw_capture`; the telemetry credential expires with the
  key. A plan passes the `raw_capture` it was approved with (on unless it
  asked for privacy mode), while a bundle from the page keeps the key's
  default, capture on. They are an
  argument, not attributes, so a form or API body cannot set them: a
  control-MCP plan passes them (`Ixway.Admin.Operations.HarnessBundleCreate`).
  Unset, the project's credential defaults apply. The project's ceilings bound
  them either way.
  """
  @spec create_bundle(scope :: term(), attrs :: map(), limits :: keyword()) ::
          {:ok, bundle()} | {:error, term()}
  def create_bundle(scope, attrs, limits \\ []) do
    with {:ok, name} <- validate_name(value(attrs, :name)),
         {:ok, project} <- active_project(value(attrs, :project_id)),
         {:ok, dialect} <- validate_dialect(value(attrs, :dialect)),
         {:ok, login} <- validate_login(value(attrs, :login)),
         {:ok, entry} <-
           validate_model(value(attrs, :model), dialect, login, {scope, project.id, attrs}),
         {:ok, base_url} <- validate_base_url(value(attrs, :base_url)) do
      limits =
        limits
        |> Keyword.take([:budget_usd, :budget_window, :expires_at, :raw_capture])
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)
        |> Map.new()

      mint_bundle(scope, name, project, {dialect, login}, entry, base_url, {attrs, limits})
    end
  end

  @doc "Models offered for the current actor's new personal or service harness key."
  @spec available_models(
          scope :: term(),
          project_id :: Ecto.UUID.t(),
          dialect :: String.t(),
          attrs :: map()
        ) :: [map()]
  def available_models(scope, project_id, dialect, attrs \\ %{}) do
    policy =
      case Access.current(scope) do
        %{actor_type: :service} ->
          %{project_id: project_id}

        %{user: %{id: id}} ->
          %{
            project_id: project_id,
            custody_kind:
              if(value(attrs, :custody_kind) == "service", do: "service", else: "personal"),
            owner_user_id: id
          }

        _ ->
          %{project_id: project_id}
      end

    ModelCatalog.entries_for_new_key(dialect, policy)
  end

  @doc "Returns copy-ready model and telemetry configuration for a minted bundle."
  @spec configuration(bundle() | unconfigured_bundle()) :: map()
  def configuration(bundle) do
    root_url = String.trim_trailing(bundle.base_url, "/v1")
    telemetry_token = shell_quote(bundle.telemetry_token)

    %{
      base_url: bundle.base_url,
      token: bundle.model_token,
      model: bundle.model,
      login: Map.get(bundle, :login, :gateway)
    }
    |> key_configuration()
    |> Map.put("telemetry", """
    export IXWAY_TELEMETRY_ENDPOINT=#{shell_quote(root_url)}
    export IXWAY_TELEMETRY_KEY=#{telemetry_token}
    export OTEL_EXPORTER_OTLP_TRACES_ENDPOINT=#{shell_quote(root_url <> "/v1/traces")}
    export OTEL_EXPORTER_OTLP_HEADERS=#{shell_quote("x-ixway-telemetry-key=#{bundle.telemetry_token}")}
    """)
    |> Map.put("codex_telemetry", codex_telemetry(root_url, bundle.telemetry_token))
    |> Map.put("claude_code_telemetry", claude_code_telemetry(root_url, bundle.telemetry_token))
  end

  @doc """
  The configuration key holding the telemetry snippet a dialect's harness can use.

  Claude Code reads none of the generic snippet's `IXWAY_TELEMETRY_*`
  variables and needs its own switches, so the `anthropic` dialect gets
  `claude_code_telemetry`. Every other dialect keeps `telemetry`.
  """
  @spec telemetry_key(dialect :: String.t()) :: String.t()
  def telemetry_key("anthropic"), do: "claude_code_telemetry"
  def telemetry_key(_dialect), do: "telemetry"

  @doc "Where the `claude_code_telemetry` block goes, for whoever shows it."
  @spec claude_code_telemetry_placement() :: String.t()
  def claude_code_telemetry_placement do
    "Merge this into the env object of ~/.claude/settings.json. Claude Code ignores " <>
      "these variables in a repository's .claude/settings.json."
  end

  @doc """
  The `env` block for Claude Code's user settings, `~/.claude/settings.json`.

  Claude Code exports nothing until `CLAUDE_CODE_ENABLE_TELEMETRY` is set,
  and its spans need the beta switch and a traces exporter as well. It ignores
  OTel exporter variables in a repository's `.claude/settings.json`, so the
  block belongs in the user settings (or managed settings).

  Only traces are exported, because `/v1/traces` is the receiver that stores
  Claude Code's data; `/v1/logs` keeps only Codex outcomes (ADR-0286) and
  there is no metrics receiver. The key and protocol are per-signal, so the
  telemetry credential never reaches a collector the user already points
  their metrics or logs at.

  `CLAUDE_CODE_PROPAGATE_TRACEPARENT` sends the active span's `traceparent`
  on each model request through `ANTHROPIC_BASE_URL`. Ixway joins that
  request to the span and strips the header before the provider. Prompts,
  tool input and tool content stay redacted: none of their `OTEL_LOG_*`
  gates are set.
  """
  @spec claude_code_telemetry(root_url :: String.t(), token :: String.t()) :: String.t()
  def claude_code_telemetry(root_url, token) do
    env = %{
      "CLAUDE_CODE_ENABLE_TELEMETRY" => "1",
      "CLAUDE_CODE_ENHANCED_TELEMETRY_BETA" => "1",
      "CLAUDE_CODE_PROPAGATE_TRACEPARENT" => "1",
      "OTEL_TRACES_EXPORTER" => "otlp",
      "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT" => root_url <> "/v1/traces",
      "OTEL_EXPORTER_OTLP_TRACES_PROTOCOL" => "http/protobuf",
      "OTEL_EXPORTER_OTLP_TRACES_HEADERS" => "x-ixway-telemetry-key=" <> token
    }

    Jason.encode!(%{"env" => env}, pretty: true) <> "\n"
  end

  @doc """
  The `[otel]` block for Codex's `config.toml`.

  Codex ignores the `OTEL_EXPORTER_OTLP_*` variables, so the `telemetry`
  snippet sends it nowhere. This block exports its logs, which carry each
  tool call's outcome, and its traces, which place the code-mode calls under
  the model call that made them (ADR-0286). User prompts are not logged.
  """
  @spec codex_telemetry(root_url :: String.t(), token :: String.t()) :: String.t()
  def codex_telemetry(root_url, token) do
    headers = ~s({ "x-ixway-telemetry-key" = #{toml_string(token)} })

    exporter = fn path ->
      ~s({ otlp-http = { endpoint = #{toml_string(root_url <> path)}, protocol = "binary", headers = #{headers} } })
    end

    """
    # ~/.codex/config.toml
    [otel]
    log_user_prompt = false
    exporter = #{exporter.("/v1/logs")}
    trace_exporter = #{exporter.("/v1/traces")}
    """
  end

  @doc """
  Copy-ready configuration for one key, by ingress dialect.

  Keyed `"anthropic"`, `"openai_chat"` and `"responses"`. `model` is
  optional: without one, the harness keeps naming its own model. `login`
  (default `:gateway`) chooses between the gateway holding the provider key
  and the harness keeping its own login; see the moduledoc.

  The key is always exported as `IXWAY_API_KEY` where the harness reads it
  from the environment.
  """
  @spec key_configuration(key_configuration_opts()) :: %{String.t() => String.t()}
  def key_configuration(%{base_url: base_url, token: token} = opts) do
    root_url = String.trim_trailing(base_url, "/")
    root_url = String.trim_trailing(root_url, "/v1")

    urls = %{root: root_url, api: root_url <> "/v1"}
    model = Map.get(opts, :model)

    case Map.get(opts, :login, :gateway) do
      :client -> client_login_configuration(urls, token, model)
      :gateway -> gateway_login_configuration(urls, token, model)
    end
  end

  @doc "The environment variable every generated configuration reads the key from."
  @spec key_env() :: String.t()
  def key_env, do: @key_env

  defp gateway_login_configuration(urls, token, model) do
    %{
      "anthropic" =>
        lines([
          "export #{@key_env}=#{shell_quote(token)}",
          "export ANTHROPIC_BASE_URL=#{shell_quote(urls.root)}",
          "export ANTHROPIC_CUSTOM_HEADERS=\"x-ixway-key: $#{@key_env}\"",
          # The key doubles as Claude Code's own credential, so it does not ask
          # for a login. The gateway never forwards an ixway key upstream.
          "export ANTHROPIC_AUTH_TOKEN=\"$#{@key_env}\"",
          model && "export ANTHROPIC_MODEL=#{shell_quote(model)}",
          "unset ANTHROPIC_API_KEY"
        ]),
      "openai_chat" =>
        lines([
          "export #{@key_env}=#{shell_quote(token)}",
          "export OPENAI_BASE_URL=#{shell_quote(urls.api)}",
          "export OPENAI_API_KEY=\"$#{@key_env}\"",
          model && "export IXWAY_MODEL=#{shell_quote(model)}"
        ]),
      "responses" =>
        lines([
          "export #{@key_env}=#{shell_quote(token)}",
          "",
          "# Add this provider to ~/.codex/config.toml.",
          model && "model = #{toml_string(model)}",
          ~s(model_provider = "ixway"),
          "",
          "[model_providers.ixway]",
          ~s(name = "Ixway"),
          "base_url = #{toml_string(urls.api)}",
          ~s(env_key = "#{@key_env}"),
          ~s(wire_api = "responses"),
          "requires_openai_auth = false"
        ])
    }
  end

  # The harness sends its own provider credential and the Ixway key beside
  # it in `x-ixway-key`, which is how a client-passthrough backend is reached.
  defp client_login_configuration(urls, token, model) do
    %{
      "anthropic" =>
        lines([
          "export #{@key_env}=#{shell_quote(token)}",
          "export ANTHROPIC_BASE_URL=#{shell_quote(urls.root)}",
          "export ANTHROPIC_CUSTOM_HEADERS=\"x-ixway-key: $#{@key_env}\"",
          model && "export ANTHROPIC_MODEL=#{shell_quote(model)}",
          "# Claude Code keeps its own login. Unset any API key so it stays on your",
          "# subscription; keep ANTHROPIC_API_KEY set only to send your own API key.",
          "unset ANTHROPIC_API_KEY"
        ]),
      "openai_chat" =>
        lines([
          "export #{@key_env}=#{shell_quote(token)}",
          "export OPENAI_BASE_URL=#{shell_quote(urls.api)}",
          model && "export IXWAY_MODEL=#{shell_quote(model)}",
          "# Keep your own OPENAI_API_KEY: it is forwarded to the provider.",
          "# Send the Ixway key as an extra header on every request:",
          "#   x-ixway-key: $#{@key_env}"
        ]),
      "responses" =>
        lines([
          "export #{@key_env}=#{shell_quote(token)}",
          "",
          "# Add this provider to ~/.codex/config.toml. Codex keeps its own",
          "# ChatGPT login and sends the Ixway key as a header.",
          model && "model = #{toml_string(model)}",
          ~s(model_provider = "ixway"),
          "",
          "[model_providers.ixway]",
          ~s(name = "Ixway"),
          "base_url = #{toml_string(urls.api)}",
          ~s(wire_api = "responses"),
          "requires_openai_auth = true",
          ~s(env_http_headers = { "x-ixway-key" = "#{@key_env}" })
        ])
    }
  end

  defp lines(lines) do
    lines
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  defp mint_bundle(scope, name, project, {dialect, login}, entry, base_url, {attrs, limits}) do
    model = entry && entry["id"]

    transaction = fn ->
      authorize_bundle!(scope, project)

      with {:ok, {model_changeset, model_token}} <-
             prepare_model(scope, Map.merge(key_attributes(name, project, entry, attrs), limits)),
           {:ok, {telemetry_changeset, telemetry_token}} <-
             prepare_telemetry(scope, project.id, name, attrs, Map.take(limits, [:expires_at])) do
        model_key = insert_or_rollback(:model_key, model_changeset)
        :ok = Keys.record_created(scope, model_key, change_source(scope))

        %{
          model_key: model_key,
          telemetry_credential: insert_or_rollback(:telemetry_credential, telemetry_changeset),
          model_token: model_token,
          telemetry_token: telemetry_token
        }
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end

    case Repo.transaction(transaction) do
      {:ok, credentials} ->
        :ok = Keys.publish_key(credentials.model_key)
        :ok = Org.ensure_key_principal(credentials.model_key)

        bundle =
          Map.merge(credentials, %{
            name: name,
            project: project,
            dialect: dialect,
            login: login,
            model: model,
            base_url: base_url
          })

        {:ok, Map.put(bundle, :configuration, configuration(bundle))}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp change_source(nil), do: "internal"
  defp change_source(_scope), do: "browser"

  defp authorize_bundle!(nil, _project), do: :ok

  defp authorize_bundle!(scope, project) do
    Ixway.Access.lock!()

    case Ixway.Access.authorize(scope, :credential_issue, project.id) do
      :ok -> :ok
      error -> Repo.rollback(elem(error, 1))
    end
  end

  defp prepare_model(nil, attrs), do: {:ok, Keys.prepare_key(attrs)}
  defp prepare_model(scope, attrs), do: Keys.prepare_key(scope, attrs)

  defp prepare_telemetry(nil, project, name, _attrs, _limits),
    do:
      {:ok,
       Execution.prepare_credential(project, %{
         name: name <> "-telemetry",
         scopes: ["traces", "annotations"]
       })}

  defp prepare_telemetry(scope, project, name, attrs, limits),
    do:
      Execution.prepare_credential(
        scope,
        project,
        Map.merge(
          %{
            name: name <> "-telemetry",
            scopes: ["traces", "annotations"],
            custody_kind: value(attrs, :custody_kind),
            service_custodian_user_id: value(attrs, :service_custodian_user_id)
          },
          limits
        )
      )

  defp key_attributes(name, project, entry, attrs) do
    base = %{
      name: name <> "-model",
      project_id: project.id,
      custody_kind: value(attrs, :custody_kind),
      service_custodian_user_id: value(attrs, :service_custodian_user_id)
    }

    # Carry the validated catalogue kind through minting. A concurrent profile
    # removal must never turn a managed selection into an unrestricted proxy key.
    case entry do
      %{"ixway_model_kind" => "intent", "id" => id} ->
        Map.merge(base, %{
          default_intent: id,
          allowed_intents: value(attrs, :allowed_intents) || [id]
        })

      # A concrete model or alias, or no model at all (the harness brings its
      # own login and names its own model): an ordinary proxy key.
      _proxy ->
        Map.merge(base, %{allowed_intents: value(attrs, :allowed_intents)})
    end
  end

  defp insert_or_rollback(step, changeset) do
    case Repo.insert(changeset) do
      {:ok, record} -> record
      {:error, changeset} -> Repo.rollback({step, changeset})
    end
  end

  defp validate_name(value) when is_binary(value) do
    name = String.trim(value)

    cond do
      name == "" ->
        {:error, {:invalid, :name, "is required"}}

      String.length(name) > 100 ->
        {:error, {:invalid, :name, "must be at most 100 characters"}}

      not Regex.match?(@name_pattern, name) ->
        {:error,
         {:invalid, :name, "may contain only letters, numbers, dots, dashes, and underscores"}}

      true ->
        {:ok, name}
    end
  end

  defp validate_name(_value), do: {:error, {:invalid, :name, "is required"}}

  defp active_project(project_id) do
    with {:ok, id} <- Ecto.UUID.cast(project_id),
         %Project{status: "active"} = project <- Repo.get(Project, id) do
      {:ok, project}
    else
      _missing_or_invalid -> {:error, {:invalid, :project_id, "must name an active project"}}
    end
  end

  defp validate_dialect(dialect) when dialect in ~w(anthropic openai_chat responses),
    do: {:ok, dialect}

  defp validate_dialect(_dialect),
    do: {:error, {:invalid, :dialect, "is not a supported ingress dialect"}}

  defp validate_login(login) when login in [nil, "", "gateway", :gateway], do: {:ok, :gateway}
  defp validate_login(login) when login in ["client", :client], do: {:ok, :client}

  defp validate_login(_login),
    do: {:error, {:invalid, :login, "must say whether the gateway or the harness signs in"}}

  # With the harness's own login there is nothing to validate: the harness
  # names its own model, and the key is an ordinary proxy key.
  defp validate_model(_model, _dialect, :client, _context), do: {:ok, nil}

  defp validate_model(model, dialect, :gateway, {scope, project_id, attrs})
       when is_binary(model) and model != "" do
    case Enum.find(available_models(scope, project_id, dialect, attrs), &(&1["id"] == model)) do
      nil -> {:error, {:invalid, :model, "is not offered for the selected harness API"}}
      entry -> {:ok, entry}
    end
  end

  defp validate_model(_model, _dialect, :gateway, _context),
    do: {:error, {:invalid, :model, "is required"}}

  defp validate_base_url(url) when is_binary(url) do
    uri = url |> String.trim() |> URI.parse()

    if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
         is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment) do
      {:ok, uri |> URI.to_string() |> String.trim_trailing("/")}
    else
      {:error,
       {:invalid, :base_url, "must be an HTTP(S) origin without credentials, query, or fragment"}}
    end
  end

  defp validate_base_url(_url), do: {:error, {:invalid, :base_url, "is required"}}

  defp value(attrs, key), do: Map.get(attrs, key, Map.get(attrs, Atom.to_string(key)))

  defp shell_quote(value) do
    "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
  end

  defp toml_string(value), do: Jason.encode!(value)
end
