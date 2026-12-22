defmodule Ixway.Observe.Harness do
  @moduledoc """
  Originating harness and evidence from the opening request (ADR-0206).

  A known `x-ixway-harness` declaration, captured in the ledger's hashed
  `capture_provenance`, takes precedence over recognized user-agent hints
  and dialect/identity heuristics.
  It is client-reported, never authenticated identity or authorization.
  Absent or invalid declarations fall back to inference; unknown is
  stored as `other`. Later requests do not rewrite the session's origin.
  `sql/0` and `source_sql/0` apply the same rules to explicit backfills.
  """

  # Accepted `x-ixway-harness` values as sent on the wire. Beyond the first
  # six, each is a client Ixway Connect configures or documents with an
  # assisted receipt (sdk/connect/README.md); some of those clients document no
  # custom-header field and so cannot send it, but a declaration is still only
  # accepted from this finite list. Stored with `-` replaced by `_`.
  @header_values ~w(codex claude-code cursor opencode pi lemieux
                    aider cline roo-code kilo-code continue zed goose copilot-vscode
                    copilot-cli crush droid qwen-code junie oh-my-pi gemini-cli)
  @reported_names Enum.map(@header_values, &String.replace(&1, "-", "_"))
  @reported_name_sql "r.capture_provenance #>> '{harness,name}'"
  @reported_sql "(r.capture_provenance #>> '{harness,source}' = 'client_header' AND " <>
                  @reported_name_sql <>
                  " IN (" <>
                  Enum.map_join(@reported_names, ",", &("'" <> &1 <> "'")) <> "))"
  # Stored names a recognized user agent can suggest. Each is distinctive to
  # one client: Lemieux's native agent, the `RooCode/<version>` agent Roo
  # Code sets on its OpenAI-compatible requests (v3.54.0 source), and the
  # `omp/<version>` default oh-my-pi's transport puts on every inference
  # request that carries no agent of its own (since 18.1.6; v19.4.0 source).
  # Generic SDK agents (`OpenAI/JS`, `ai-sdk-openai-compatible`) never qualify.
  @hint_names ~w(lemieux roo_code oh_my_pi)
  @hint_name_sql "r.capture_provenance #>> '{harness_hint,name}'"
  @hint_sql "(r.capture_provenance #>> '{harness_hint,source}' = 'user_agent' AND " <>
              @hint_name_sql <>
              " IN (" <> Enum.map_join(@hint_names, ",", &("'" <> &1 <> "'")) <> "))"

  # Agents whose release Ixway records, each verified against the client's
  # own source on 2026-11-30 unless noted below, as `{prefixes, pattern, name}`.
  # The pattern's one capture is the release; the rest of the agent, which
  # can name the operating system and machine, is never kept.
  #
  #   * Codex CLI: `{originator}/{version} ({os} {os_version}; {arch})
  #     {terminal}`, originator `codex_cli_rs` or `codex_exec` (codex-rs
  #     `login/src/auth/default_client.rs`), e.g.
  #     `codex_exec/0.147.0 (Mac OS 15.5.0; arm64) Apple_Terminal/455.1`.
  #   * Kilo Code: `Kilo-Code/{version}` (`packages/opencode/src/kilocode/const.ts`).
  #   * Gemini CLI: `GeminiCLI[-{client}]/{version}/{model} ({platform}; …)`
  #     (`packages/core/src/core/contentGenerator.ts`).
  #   * Qwen Code: `QwenCode/{version} ({platform}; {arch})` (its OpenAI
  #     provider; its Anthropic generator sends `claude-cli/…` too).
  #   * Zed: `Zed/{version} ({os}; {arch})` (`crates/zed/src/main.rs`).
  #   * Claude Code, verified on 2026-12-01 against a real request from
  #     Claude Code 2.1.332: `claude-cli/2.1.332 (external, {entrypoint},
  #     agent-sdk/0.3.330)`, where the entrypoint is `cli`, `sdk-ts` and so on.
  #     The parenthesised part varies by entrypoint; only
  #     `claude-cli/{version} (` is relied on.
  #
  # None of these names is a hint for inference (`@hint_names`): a version
  # is only attached to a session whose harness already derives to the same
  # name, by declaration or by the existing rules. That guard is what makes
  # `claude-cli/` safe to read: Qwen Code sends it as well, so it never
  # labels a session Claude Code, and a session that derives to Qwen Code
  # or to `other` gets no Claude Code version from it.
  @semver "(\\d{1,6}(?:\\.\\d{1,6}){1,3}(?:-[0-9A-Za-z.]{1,32})?)"
  # Each entry leads with a literal prefix so an unrelated agent costs one
  # binary comparison per entry, never a regex run, on the request path.
  @versioned_agents [
    {["codex_exec/", "codex_cli_rs/"],
     Regex.compile!("\\A(?:codex_exec|codex_cli_rs)/" <> @semver <> " \\("), "codex"},
    {["Kilo-Code/"], Regex.compile!("\\AKilo-Code/" <> @semver <> "\\z"), "kilo_code"},
    {["GeminiCLI"], Regex.compile!("\\AGeminiCLI(?:-[0-9A-Za-z_.-]{1,64})?/" <> @semver <> "/"),
     "gemini_cli"},
    {["QwenCode/"], Regex.compile!("\\AQwenCode/" <> @semver <> " \\("), "qwen_code"},
    {["Zed/"], Regex.compile!("\\AZed/" <> @semver <> " \\("), "zed"},
    {["claude-cli/"], Regex.compile!("\\Aclaude-cli/" <> @semver <> " \\("), "claude_code"}
  ]
  @release ~r/\A\d{1,6}(?:\.\d{1,6}){1,3}\z/

  @doc """
  A finite hint from a single recognized, client-distinctive user-agent header.

  For an allowlisted agent whose format is verified, the hint also carries
  the client's release `version`, bounded to a release-number pattern. The
  raw user agent is never stored: it can name the operating system and the
  machine. A versioned hint for a name outside `@hint_names` carries a
  version only; the session's harness still comes from the declaration or
  the existing rules.
  """
  @spec user_agent_hint(values :: [String.t()]) :: map() | nil
  def user_agent_hint(["Lemieux-Ixway/1"]), do: hint("lemieux")

  def user_agent_hint(["RooCode/" <> version]) do
    if Regex.match?(@release, version), do: hint("roo_code", version)
  end

  # oh-my-pi sends `omp/<version>` on every inference request (18.1.6 onward).
  def user_agent_hint(["omp/" <> version]) do
    if Regex.match?(@release, version), do: hint("oh_my_pi", version)
  end

  def user_agent_hint([value]) when is_binary(value) do
    Enum.find_value(@versioned_agents, fn {prefixes, pattern, name} ->
      with true <- String.starts_with?(value, prefixes),
           [version] <- Regex.run(pattern, value, capture: :all_but_first) do
        hint(name, version)
      else
        _ -> nil
      end
    end)
  end

  def user_agent_hint(_values), do: nil

  defp hint(name), do: %{"name" => name, "source" => "user_agent"}
  defp hint(name, version), do: Map.put(hint(name), "version", version)

  @doc """
  The session's client version: the user-agent hint's version, only when the
  hint names the same harness the request derives to. A version from one
  client is never attached to a session another client opened.
  """
  @spec client_version(request :: map()) :: String.t() | nil
  def client_version(
        %{
          capture_provenance: %{
            "harness_hint" => %{"name" => name, "source" => "user_agent", "version" => version}
          }
        } = request
      )
      when is_binary(version) do
    if derive(request) == name and Regex.match?(~r/\A[0-9A-Za-z.\-]{1,64}\z/, version),
      do: version
  end

  def client_version(_request), do: nil

  @doc "Every accepted `x-ixway-harness` value, as a client sends it."
  @spec header_values() :: [String.t()]
  def header_values, do: @header_values

  @doc "The stored harness name for one accepted header value, or nil."
  @spec declared(value :: String.t()) :: String.t() | nil
  def declared(value) when value in @header_values, do: String.replace(value, "-", "_")
  def declared(_value), do: nil

  @doc "Every value a session's `harness` can hold, for a filter's options."
  @spec names() :: [String.t()]
  def names, do: @reported_names ++ ["other"]

  @doc "Prefers the reported harness and falls back to inference from the opening request."
  @spec derive(map()) :: String.t()
  def derive(request) do
    reported(request) || inferred(request)
  end

  @doc "Distinguishes client-reported, inferred and unknown harness attribution."
  @spec source(map()) :: String.t()
  def source(request) do
    cond do
      reported(request) -> "client_reported"
      inferred(request) != "other" -> "inferred"
      true -> "unknown"
    end
  end

  defp reported(%{
         capture_provenance: %{"harness" => %{"name" => name, "source" => "client_header"}}
       })
       when name in @reported_names, do: name

  defp reported(_), do: nil

  defp inferred(request) do
    dialect = to_string(request[:ingress_dialect] || "")

    cond do
      name = user_agent(request) -> name
      dialect == "responses" -> "codex"
      dialect == "anthropic" and asserted?(request) -> "claude_code"
      true -> "other"
    end
  end

  defp user_agent(%{
         capture_provenance: %{"harness_hint" => %{"name" => name, "source" => "user_agent"}}
       })
       when name in @hint_names,
       do: name

  defp user_agent(_request), do: nil

  defp asserted?(request), do: is_binary(request[:account_uuid]) or is_binary(request[:device_id])

  @doc "Equivalent SQL over the gateway_requests alias r."
  @spec sql() :: String.t()
  def sql do
    """
    CASE
      WHEN #{@reported_sql} THEN #{@reported_name_sql}
      WHEN #{@hint_sql} THEN #{@hint_name_sql}
      WHEN r.ingress_dialect = 'responses' THEN 'codex'
      WHEN r.ingress_dialect = 'anthropic'
           AND (r.account_uuid IS NOT NULL OR r.device_id IS NOT NULL) THEN 'claude_code'
      ELSE 'other'
    END
    """
  end

  @doc "Returns the SQL expression used to classify harness evidence in reporting queries."
  @spec source_sql() :: String.t()
  def source_sql do
    """
    CASE
      WHEN #{@reported_sql} THEN 'client_reported'
      WHEN #{@hint_sql} THEN 'inferred'
      WHEN r.ingress_dialect = 'responses' OR
           (r.ingress_dialect = 'anthropic' AND
            (r.account_uuid IS NOT NULL OR r.device_id IS NOT NULL)) THEN 'inferred'
      ELSE 'unknown'
    END
    """
  end
end
