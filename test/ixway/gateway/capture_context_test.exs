defmodule Ixway.Gateway.CaptureContextTest do
  use ExUnit.Case, async: true

  alias Ixway.Execution.Project
  alias Ixway.Gateway.{CaptureContext, Key, WorkContext}

  test "a recognized user agent is a hint, independent of an explicit declaration" do
    key = %Key{id: Ecto.UUID.generate(), project_id: Project.default_id(), name: "fixture"}

    conn =
      Plug.Test.conn(:post, "/v1/chat/completions")
      |> Plug.Conn.put_req_header("user-agent", "Lemieux-Ixway/1")

    assert CaptureContext.build(conn, key, %{}).provenance["harness_hint"] == %{
             "name" => "lemieux",
             "source" => "user_agent"
           }

    declared = Plug.Conn.put_req_header(conn, "x-ixway-harness", "pi")
    assert CaptureContext.build(declared, key, %{}).provenance["harness"]["name"] == "pi"

    for values <- [
          ["Lemieux-Ixway/1-extra"],
          ["fake Lemieux-Ixway/1"],
          ["Lemieux-Ixway/1", "other"]
        ] do
      invalid = %{conn | req_headers: Enum.map(values, &{"user-agent", &1})}
      refute Map.has_key?(CaptureContext.build(invalid, key, %{}).provenance, "harness_hint")
    end
  end

  test "a versioned agent stores its release, never the raw user agent" do
    key = %Key{id: Ecto.UUID.generate(), project_id: Project.default_id(), name: "fixture"}
    agent = "codex_exec/0.147.0 (Mac OS 15.5.0; arm64) Apple_Terminal/455.1"

    conn =
      Plug.Test.conn(:post, "/v1/responses")
      |> Plug.Conn.put_req_header("user-agent", agent)

    provenance = CaptureContext.build(conn, key, %{}).provenance

    assert provenance["harness_hint"] == %{
             "name" => "codex",
             "source" => "user_agent",
             "version" => "0.147.0"
           }

    encoded = Jason.encode!(provenance)
    refute encoded =~ "Mac OS"
    refute encoded =~ "arm64"
    refute encoded =~ "Apple_Terminal"

    claude =
      Plug.Test.conn(:post, "/v1/messages")
      |> Plug.Conn.put_req_header(
        "user-agent",
        "claude-cli/2.1.332 (external, sdk-ts, agent-sdk/0.3.330)"
      )

    claude_provenance = CaptureContext.build(claude, key, %{}).provenance

    assert claude_provenance["harness_hint"] == %{
             "name" => "claude_code",
             "source" => "user_agent",
             "version" => "2.1.332"
           }

    refute Jason.encode!(claude_provenance) =~ "agent-sdk"

    unlisted =
      Plug.Test.conn(:post, "/v1/messages")
      |> Plug.Conn.put_req_header("user-agent", "Cline/1.0.0")

    refute Map.has_key?(CaptureContext.build(unlisted, key, %{}).provenance, "harness_hint")
  end

  test "known harness declarations are bounded, duplicate-safe and independent of application" do
    key = %Key{id: Ecto.UUID.generate(), project_id: Project.default_id(), name: "fixture"}

    for name <-
          ~w(codex claude-code cursor opencode pi lemieux aider cline roo-code kilo-code
             continue zed goose copilot-vscode copilot-cli crush droid qwen-code junie
             oh-my-pi) do
      conn =
        Plug.Test.conn(:post, "/v1/messages")
        |> Plug.Conn.put_req_header("x-ixway-harness", name)
        |> Plug.Conn.put_req_header("x-ixway-application", "my-project")

      context = CaptureContext.build(conn, key, %{})

      assert context.provenance["harness"] == %{
               "name" => String.replace(name, "-", "_"),
               "source" => "client_header"
             }

      assert context.assertions.application_name == "my-project"
    end

    for values <- [
          [""],
          ["not-a-known-harness"],
          [String.duplicate("x", 1024)],
          ["pi", "codex"],
          ["PI"],
          ["oh_my_pi"],
          ["qwen"],
          ["antigravity"],
          ["pi\nsecret"]
        ] do
      conn = %{
        Plug.Test.conn(:post, "/v1/messages")
        | req_headers: Enum.map(values, &{"x-ixway-harness", &1})
      }

      assert CaptureContext.build(conn, key, %{}).provenance["harness"] == %{
               "source" => "invalid_client_header"
             }
    end

    refute Map.has_key?(
             CaptureContext.build(Plug.Test.conn(:post, "/"), key, %{}).provenance,
             "harness"
           )
  end

  test "keeps bounded assertions and records invalid values without storing them" do
    key = %Key{id: Ecto.UUID.generate(), project_id: Project.default_id(), name: "fixture"}

    conn =
      Plug.Test.conn(:post, "/v1/messages")
      |> Plug.Conn.put_req_header("x-ixway-application", "support-agent")
      |> Plug.Conn.put_req_header("x-ixway-workflow", String.duplicate("x", 256))

    capture = CaptureContext.build(conn, key, %{id: "session", source: "client_header"})

    assert CaptureContext.assertion(capture, :application_name) == "support-agent"
    assert CaptureContext.assertion(capture, :workflow_name) == nil
    assert capture.provenance["assertions"]["application_name"] == "client_header"
    assert capture.provenance["assertions"]["workflow_name"] == "invalid_client_header"
    assert capture.project_id == Project.default_id()
    assert capture.id == "session"
  end

  test "captures descriptive work context independently of key project custody" do
    project_id = Ecto.UUID.generate()
    key = %Key{id: Ecto.UUID.generate(), project_id: project_id, name: "fixture"}

    conn =
      Plug.Test.conn(:post, "/v1/responses")
      |> Plug.Conn.put_req_header(
        "x-ixway-work-context",
        Jason.encode!(%{
          name: "Project \"notes\"",
          repository: "forge.example/team/notes",
          workspace: "/home/alice/notes"
        })
      )

    captured = CaptureContext.build(conn, key, %{})
    assert captured.project_id == project_id

    assert captured.provenance["work_context"] == %{
             "source" => "client_header",
             "context" => %{
               "name" => "Project \"notes\"",
               "repository" => "forge.example/team/notes",
               "workspace" => "~/notes"
             }
           }

    refute inspect(captured.provenance) =~ "alice"
  end

  test "work context refuses duplicate, malformed, unknown, overlong and credential-bearing fields" do
    key = %Key{id: Ecto.UUID.generate(), project_id: Project.default_id(), name: "fixture"}
    valid = Jason.encode!(%{name: "notes", workspace: "/workspace"})

    for values <- [
          [valid, valid],
          [""],
          ["not-json"],
          ["[]"],
          ["{}"],
          ["{\"name\":\"one\",\"name\":\"two\"}"],
          [Jason.encode!(%{name: "notes", project_id: Ecto.UUID.generate()})],
          [Jason.encode!(%{name: "notes", source: "trusted"})],
          [Jason.encode!(%{name: 42})],
          [Jason.encode!(%{name: "\nsecret"})],
          [Jason.encode!(%{name: "<instructions>"})],
          [Jason.encode!(%{name: "\u0085control"})],
          [Jason.encode!(%{name: String.duplicate("x", 121)})],
          [Jason.encode!(%{name: String.duplicate("é", 61)})],
          [Jason.encode!(%{workspace: String.duplicate("/", 401)})],
          [Jason.encode!(%{workspace: "relative/repo"})],
          [Jason.encode!(%{repository: "https://alice:secret@forge.example/team/notes.git"})],
          [Jason.encode!(%{repository: "forge.example/../notes"})],
          [valid <> String.duplicate(" ", 1025)],
          [<<255>>]
        ] do
      conn = %{
        Plug.Test.conn(:post, "/v1/messages")
        | req_headers: Enum.map(values, &{"x-ixway-work-context", &1})
      }

      captured = CaptureContext.build(conn, key, %{})
      assert captured.project_id == key.project_id

      assert captured.provenance["work_context"] == %{
               "source" => "invalid_client_header"
             }
    end

    refute Map.has_key?(
             CaptureContext.build(Plug.Test.conn(:post, "/"), key, %{}).provenance,
             "work_context"
           )
  end

  test "work context accepts exactly one KiB but never the next byte" do
    key = %Key{id: Ecto.UUID.generate(), project_id: Project.default_id(), name: "fixture"}
    body = Jason.encode!(%{name: "notes"})
    value = body <> String.duplicate(" ", 1024 - byte_size(body))
    conn = Plug.Test.conn(:post, "/") |> Plug.Conn.put_req_header("x-ixway-work-context", value)

    assert CaptureContext.build(conn, key, %{}).provenance["work_context"]["source"] ==
             "client_header"

    conn = Plug.Conn.put_req_header(conn, "x-ixway-work-context", value <> " ")

    assert CaptureContext.build(conn, key, %{}).provenance["work_context"] == %{
             "source" => "invalid_client_header"
           }
  end

  test "ASCII JSON escapes round-trip Unicode project names" do
    key = %Key{id: Ecto.UUID.generate(), project_id: Project.default_id(), name: "fixture"}
    value = ~S({"name":"\u8a08\u753b \ud83e\uddf9","workspace":"/workspace"})
    conn = Plug.Test.conn(:post, "/") |> Plug.Conn.put_req_header("x-ixway-work-context", value)

    assert CaptureContext.build(conn, key, %{}).provenance["work_context"]["context"] == %{
             "name" => "計画 🧹",
             "workspace" => "/workspace"
           }
  end

  test "home-like repository owners and nested workspace folders survive capture and replay" do
    key = %Key{id: Ecto.UUID.generate(), project_id: Project.default_id(), name: "fixture"}

    for owner <- ~w(home Users) do
      context = %{
        "name" => "notes",
        "repository" => "forge.example/#{owner}/notes",
        "workspace" => "/workspace/#{owner}/notes"
      }

      conn =
        Plug.Test.conn(:post, "/")
        |> Plug.Conn.put_req_header("x-ixway-work-context", Jason.encode!(context))

      provenance = CaptureContext.build(conn, key, %{}).provenance
      assert provenance["work_context"]["context"] == context
      assert WorkContext.from_provenance(provenance) == context
    end
  end

  test "equivalent absolute home prefixes cannot retain a username in immutable provenance" do
    key = %Key{id: Ecto.UUID.generate(), project_id: Project.default_id(), name: "fixture"}

    for workspace <- ["//home/alice/notes", "/home//alice/notes", "/Users///alice/notes"] do
      conn =
        Plug.Test.conn(:post, "/")
        |> Plug.Conn.put_req_header(
          "x-ixway-work-context",
          Jason.encode!(%{workspace: workspace})
        )

      provenance = CaptureContext.build(conn, key, %{}).provenance
      assert provenance["work_context"]["context"] == %{"workspace" => "~/notes"}
      assert WorkContext.from_provenance(provenance) == %{"workspace" => "~/notes"}
      refute inspect(provenance) =~ "alice"
    end
  end
end
