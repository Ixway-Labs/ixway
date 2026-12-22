defmodule Ixway.Observe.HarnessTest do
  use Ixway.DataCase, async: true

  alias Ixway.Observe.Harness

  @legacy_cases [
    {%{ingress_dialect: "responses", account_uuid: nil, device_id: "install-1"}, "codex"},
    {%{ingress_dialect: "anthropic", account_uuid: "acct", device_id: nil}, "claude_code"},
    {%{ingress_dialect: "anthropic", account_uuid: nil, device_id: "dev"}, "claude_code"},
    {%{ingress_dialect: "anthropic", account_uuid: nil, device_id: nil}, "other"},
    {%{ingress_dialect: "openai_chat", account_uuid: "acct", device_id: nil}, "other"},
    {%{ingress_dialect: nil, account_uuid: nil, device_id: nil}, "other"}
  ]

  @reported_names ~w(codex claude_code cursor opencode pi lemieux aider cline roo_code
                     kilo_code continue zed goose copilot_vscode copilot_cli crush droid
                     qwen_code junie oh_my_pi gemini_cli)

  @reported_cases (for name <- @reported_names do
                     {%{
                        ingress_dialect: "responses",
                        account_uuid: nil,
                        device_id: nil,
                        capture_provenance: %{
                          "harness" => %{"name" => name, "source" => "client_header"}
                        }
                      }, name}
                   end)

  @hint_cases [
    {%{
       ingress_dialect: "openai_chat",
       account_uuid: nil,
       device_id: nil,
       capture_provenance: %{"harness_hint" => %{"name" => "lemieux", "source" => "user_agent"}}
     }, "lemieux"},
    {%{
       ingress_dialect: "responses",
       account_uuid: nil,
       device_id: nil,
       capture_provenance: %{"harness_hint" => %{"name" => "lemieux", "source" => "user_agent"}}
     }, "lemieux"},
    {%{
       ingress_dialect: "responses",
       account_uuid: nil,
       device_id: nil,
       capture_provenance: %{
         "harness" => %{"name" => "pi", "source" => "client_header"},
         "harness_hint" => %{"name" => "lemieux", "source" => "user_agent"}
       }
     }, "pi"},
    {%{
       ingress_dialect: "openai_chat",
       account_uuid: nil,
       device_id: nil,
       capture_provenance: %{"harness_hint" => %{"name" => "pi", "source" => "user_agent"}}
     }, "other"},
    {%{
       ingress_dialect: "openai_chat",
       account_uuid: nil,
       device_id: nil,
       capture_provenance: %{"harness_hint" => %{"name" => "roo_code", "source" => "user_agent"}}
     }, "roo_code"},
    {%{
       ingress_dialect: "openai_chat",
       account_uuid: nil,
       device_id: nil,
       capture_provenance: %{
         "harness" => %{"name" => "cline", "source" => "client_header"},
         "harness_hint" => %{"name" => "roo_code", "source" => "user_agent"}
       }
     }, "cline"},
    {%{
       ingress_dialect: "openai_chat",
       account_uuid: nil,
       device_id: nil,
       capture_provenance: %{"harness_hint" => %{"name" => "oh_my_pi", "source" => "user_agent"}}
     }, "oh_my_pi"},
    # A rejected declaration carries no name, so the user agent still decides.
    {%{
       ingress_dialect: "openai_chat",
       account_uuid: nil,
       device_id: nil,
       capture_provenance: %{
         "harness" => %{"source" => "invalid_client_header"},
         "harness_hint" => %{"name" => "oh_my_pi", "source" => "user_agent"}
       }
     }, "oh_my_pi"},
    {%{
       ingress_dialect: "anthropic",
       account_uuid: "account",
       device_id: nil,
       capture_provenance: %{"harness_hint" => %{"name" => "oh_my_pi", "source" => "user_agent"}}
     }, "oh_my_pi"}
  ]

  @cases @legacy_cases ++ @reported_cases ++ @hint_cases

  test "each accepted header value maps to one stored name with a product label" do
    assert Harness.declared("oh-my-pi") == "oh_my_pi"
    assert Harness.declared("copilot-vscode") == "copilot_vscode"

    for value <- ["oh_my_pi", "Aider", "antigravity", "copilot", ""] do
      assert Harness.declared(value) == nil
    end

    assert Enum.map(Harness.header_values(), &Harness.declared/1) == @reported_names
    assert Harness.names() == @reported_names ++ ["other"]

    labels = Map.new(@reported_names, &{&1, IxwayWeb.Terms.label(:harness, &1)})
    assert labels["oh_my_pi"] == "oh-my-pi"
    assert labels["copilot_vscode"] == "Copilot (VS Code)"
    assert labels["qwen_code"] == "Qwen Code"
    assert labels |> Map.values() |> Enum.uniq() |> length() == length(@reported_names)
  end

  test "only client-distinctive captured user agents are recognized" do
    assert Harness.user_agent_hint(["Lemieux-Ixway/1"]) == %{
             "name" => "lemieux",
             "source" => "user_agent"
           }

    for values <- [[], ["Lemieux-Ixway/1.0"], ["Lemieux-Ixway/1", "other"], ["lemieux"], [nil]] do
      assert Harness.user_agent_hint(values) == nil
    end

    # GitHub Copilot CLI 1.0.117 sends its bundled SDKs' generic agents, which
    # every other client on those SDKs shares: it declares itself by header.
    for values <- [["OpenAI/JS 5.20.1"], ["Anthropic/JS 0.94.0"]] do
      assert Harness.user_agent_hint(values) == nil
    end

    # Roo Code 3.54.0 sets `RooCode/<version>` on its OpenAI-compatible client;
    # the release rides along, bounded to the pattern that admitted it.
    for version <- ["3.54.0", "3.54", "10.0.1.2"] do
      assert Harness.user_agent_hint(["RooCode/" <> version]) == %{
               "name" => "roo_code",
               "source" => "user_agent",
               "version" => version
             }
    end

    # Cline 4.1.28's OpenAI Compatible provider sends the AI SDK's generic
    # agent, and Kilo Code's own agent is not Roo Code's.
    for values <- [
          ["ai-sdk-openai-compatible/3.0.67 ai-sdk-provider-utils/5.0.58 node.js/22"],
          ["RooCode/"],
          ["RooCode/3"],
          ["RooCode/3.54.0 extra"],
          ["RooCode/3.54.0-nightly"],
          ["roocode/3.54.0"],
          ["RooCode/3.54.0", "RooCode/3.54.0"]
        ] do
      assert Harness.user_agent_hint(values) == nil
    end

    # oh-my-pi's transport defaults every inference request to
    # `omp/<version>` (18.1.6 onward; `USER_AGENT` in v19.4.0's pi-utils).
    for version <- ["19.4.0", "18.1.6", "20.0"] do
      assert Harness.user_agent_hint(["omp/" <> version]) == %{
               "name" => "oh_my_pi",
               "source" => "user_agent",
               "version" => version
             }
    end

    # Upstream Pi is a different client, and a bare or decorated `omp` is not
    # the agent oh-my-pi sends.
    for values <- [
          ["omp"],
          ["omp/"],
          ["omp/19"],
          ["omp/19.4.0 (darwin)"],
          ["omp/19.4.0-beta.1"],
          ["OMP/19.4.0"],
          ["pi/0.70.2"],
          ["oh-my-pi/19.4.0"],
          ["omp/19.4.0", "omp/19.4.0"]
        ] do
      assert Harness.user_agent_hint(values) == nil
    end
  end

  test "a Codex user agent yields its release and nothing else about the machine" do
    # The synthetic Codex wire fixture's agent (no real client fingerprint).
    agent =
      "test/support/fixtures/codex_wire/codex_turn2_headers.json"
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("user-agent")

    assert Harness.user_agent_hint([agent]) == %{
             "name" => "codex",
             "source" => "user_agent",
             "version" => "0.0.0"
           }

    assert Harness.user_agent_hint(["codex_cli_rs/0.48.0-alpha.3 (Ubuntu 24.4.0; x86_64) xterm"]) ==
             %{"name" => "codex", "source" => "user_agent", "version" => "0.48.0-alpha.3"}

    # Formats read from each client's source on 2026-11-30. Kilo Code's agent
    # names Kilo Code, never Roo Code.
    for {agent, name, version} <- [
          {"Kilo-Code/7.0.0", "kilo_code", "7.0.0"},
          {"GeminiCLI/0.21.0/gemini-3-pro (darwin; arm64; terminal)", "gemini_cli", "0.21.0"},
          {"GeminiCLI-a2a/0.21.0/gemini-3-pro (linux; x64; ide)", "gemini_cli", "0.21.0"},
          {"QwenCode/0.6.1 (darwin; arm64)", "qwen_code", "0.6.1"},
          {"Zed/0.215.3 (macos; aarch64)", "zed", "0.215.3"},
          # Claude Code 2.1.332 driven by the TypeScript Agent SDK (entrypoint sdk-ts).
          {"claude-cli/2.1.332 (external, sdk-ts, agent-sdk/0.3.330)", "claude_code", "2.1.332"},
          {"claude-cli/2.1.220 (external, cli)", "claude_code", "2.1.220"}
        ] do
      assert Harness.user_agent_hint([agent]) ==
               %{"name" => name, "source" => "user_agent", "version" => version}
    end

    for values <- [
          ["codex_exec/"],
          ["codex_exec/latest (Mac OS 27.0.0; arm64)"],
          ["codex_exec/0.147.0(Mac OS)"],
          ["codex_exec/" <> String.duplicate("1", 7) <> ".0"],
          ["codex_vscode/0.147.0 (Mac OS 27.0.0; arm64)"],
          ["claude-cli/2.1.332"],
          ["claude-cli/latest (external, cli)"],
          ["claude-cli/2.1.332(external, cli)"],
          ["Claude-CLI/2.1.332 (external, cli)"],
          ["Kilo-Code/7.0.0 extra"],
          ["Zed/0.215.3"],
          ["Cline/1.0.0"],
          ["opencode/latest/1.0.0/cli"],
          ["codex_exec/0.147.0", "codex_exec/0.147.0"]
        ] do
      assert Harness.user_agent_hint(values) == nil, inspect(values)
    end

    # A Codex hint names no harness: inference is unchanged.
    request = %{
      capture_provenance: %{"harness_hint" => Harness.user_agent_hint([agent])},
      ingress_dialect: "openai_chat"
    }

    assert Harness.derive(request) == "other"
  end

  test "client_version/1 reports a hint's release only for the harness the session derives to" do
    codex = %{"name" => "codex", "source" => "user_agent", "version" => "0.147.0"}
    roo = %{"name" => "roo_code", "source" => "user_agent", "version" => "3.54.0"}

    assert Harness.client_version(%{
             capture_provenance: %{"harness_hint" => codex},
             ingress_dialect: "responses"
           }) == "0.147.0"

    assert Harness.client_version(%{
             capture_provenance: %{"harness_hint" => roo},
             ingress_dialect: "openai_chat"
           }) == "3.54.0"

    for request <- [
          # A Codex agent on a session declared as another harness.
          %{
            capture_provenance: %{
              "harness_hint" => codex,
              "harness" => %{"name" => "cursor", "source" => "client_header"}
            },
            ingress_dialect: "responses"
          },
          # A Codex agent on a session that derives to no harness.
          %{capture_provenance: %{"harness_hint" => codex}, ingress_dialect: "openai_chat"},
          # A hint without a version, and an unlisted agent's absence.
          %{
            capture_provenance: %{
              "harness_hint" => %{"name" => "lemieux", "source" => "user_agent"}
            }
          },
          %{capture_provenance: %{}, ingress_dialect: "responses"},
          %{}
        ] do
      assert Harness.client_version(request) == nil, inspect(request)
    end
  end

  describe "the claude-cli agent" do
    # Qwen Code's Anthropic generator sends `claude-cli/` too, so the hint
    # carries a version and never a harness.
    @claude_cli Harness.user_agent_hint([
                  "claude-cli/2.1.332 (external, sdk-ts, agent-sdk/0.3.330)"
                ])

    defp claude_cli(overrides) do
      Map.merge(
        %{
          capture_provenance: %{"harness_hint" => @claude_cli},
          ingress_dialect: "anthropic",
          account_uuid: nil,
          device_id: nil
        },
        Map.new(overrides)
      )
    end

    defp declared(name),
      do: %{
        "harness_hint" => @claude_cli,
        "harness" => %{"name" => name, "source" => "client_header"}
      }

    test "a session that derives to Claude Code gets the release" do
      for request <- [
            # Declared.
            claude_cli(capture_provenance: declared("claude_code")),
            # Inferred by the existing rule: the Anthropic dialect with a body-asserted identity.
            claude_cli(account_uuid: "acct-1"),
            claude_cli(device_id: "device-1")
          ] do
        assert Harness.derive(request) == "claude_code", inspect(request)
        assert Harness.client_version(request) == "2.1.332", inspect(request)
      end
    end

    test "a Qwen Code session sending it is neither relabelled nor versioned as Claude Code" do
      qwen = claude_cli(capture_provenance: declared("qwen_code"), account_uuid: "acct-1")

      assert Harness.derive(qwen) == "qwen_code"
      assert Harness.source(qwen) == "client_reported"
      assert Harness.client_version(qwen) == nil
    end

    test "a session that derives to other gets nothing, and the hint infers no harness" do
      for request <- [claude_cli([]), claude_cli(ingress_dialect: "openai_chat")] do
        assert Harness.derive(request) == "other", inspect(request)
        assert Harness.source(request) == "unknown", inspect(request)
        assert Harness.client_version(request) == nil, inspect(request)
      end
    end

    test "the backfill's SQL ignores it the same way" do
      for request <- [
            claude_cli([]),
            claude_cli(account_uuid: "acct-1"),
            claude_cli(capture_provenance: declared("qwen_code"))
          ] do
        %{rows: [[answer, source]]} =
          Repo.query!(
            "SELECT #{Harness.sql()}, #{Harness.source_sql()} FROM (VALUES ($1::text, $2::text, $3::text, $4::jsonb)) " <>
              "AS r(ingress_dialect, account_uuid, device_id, capture_provenance)",
            [
              request.ingress_dialect,
              request.account_uuid,
              request.device_id,
              request.capture_provenance
            ]
          )

        assert {answer, source} == {Harness.derive(request), Harness.source(request)}
      end
    end
  end

  test "invalid declarations cannot gain client-reported provenance" do
    for assertion <- [
          nil,
          %{},
          %{"name" => "pi"},
          %{"name" => "made-up", "source" => "client_header"},
          %{"name" => "pi", "source" => "invalid_client_header"}
        ] do
      request = %{capture_provenance: %{"harness" => assertion}, ingress_dialect: "responses"}
      assert Harness.derive(request) == "codex"
      assert Harness.source(request) == "inferred"
    end

    assert Harness.source(%{}) == "unknown"
  end

  test "derive/1 names the harness from dialect and body-asserted identity" do
    for {request, expected} <- @cases do
      assert Harness.derive(request) == expected, inspect(request)
    end

    # Envelope-side callers pass the dialect as an atom.
    assert Harness.derive(%{ingress_dialect: :responses}) == "codex"
  end

  test "the backfill's SQL agrees with derive/1 on every case" do
    for {request, expected} <- @cases do
      %{rows: [[answer, source]]} =
        Repo.query!(
          "SELECT #{Harness.sql()}, #{Harness.source_sql()} FROM (VALUES ($1::text, $2::text, $3::text, $4::jsonb)) " <>
            "AS r(ingress_dialect, account_uuid, device_id, capture_provenance)",
          [
            request.ingress_dialect,
            request.account_uuid,
            request.device_id,
            request[:capture_provenance]
          ]
        )

      assert answer == expected, inspect(request)
      assert source == Harness.source(request)
    end
  end
end
