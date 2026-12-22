defmodule IxwayWeb.ExecutionAnnotationControllerTest do
  use IxwayWeb.ConnCase, async: true

  import Ecto.Query

  alias Ixway.Execution
  alias Ixway.Execution.{Artifact, Outcome, Project}
  alias Ixway.Repo

  @trace_id "4bf92f3577b34da6a3ce929d0e0e4736"

  setup do
    default = Repo.get!(Project, Project.default_id())

    {:ok, _credential, token} =
      Execution.create_credential(default.id, %{name: unique("default")})

    {:ok, other} =
      Execution.create_project(%{slug: unique("other"), name: "Other project"})

    %{project: default, token: token, other: other}
  end

  test "a delayed named outcome is idempotent and credential-scoped", %{
    conn: conn,
    token: token,
    project: project,
    other: other
  } do
    params = %{
      trace_id: @trace_id,
      name: "ticket_resolved",
      value: true,
      eligible: true,
      source_kind: "business_system",
      rubric_name: "support-resolution",
      rubric_version: "2026-08",
      idempotency_key: "ticket-42-resolved"
    }

    assert conn
           |> authenticated(token)
           |> post(~p"/api/telemetry/outcomes", params)
           |> json_response(201) == %{
             "data" => %{"status" => "created"}
           }

    assert build_conn()
           |> authenticated(token)
           |> post(~p"/api/telemetry/outcomes", params)
           |> json_response(200) == %{
             "data" => %{"status" => "duplicate"}
           }

    assert Repo.aggregate(from(o in Outcome, where: o.project_id == ^project.id), :count) == 1
    assert Repo.aggregate(from(o in Outcome, where: o.project_id == ^other.id), :count) == 0
  end

  test "artifact metadata is accepted without storing an artifact payload", %{
    conn: conn,
    token: token,
    project: project
  } do
    response =
      conn
      |> authenticated(token)
      |> post(~p"/api/telemetry/artifacts", %{
        trace_id: @trace_id,
        name: "answer.md",
        kind: "document",
        uri: "s3://bucket/answer.md",
        content_sha256: String.duplicate("ab", 32),
        metadata: %{format: "markdown"},
        idempotency_key: "artifact-42"
      })

    assert json_response(response, 201)["data"]["status"] == "created"
    artifact = Repo.one!(from a in Artifact, where: a.project_id == ^project.id)
    assert artifact.uri == "s3://bucket/answer.md"
    assert byte_size(artifact.content_hash) == 32
    assert artifact.metadata == %{"format" => "markdown"}
  end

  test "model keys and absent credentials cannot write annotations", %{conn: conn} do
    assert conn |> post(~p"/api/telemetry/outcomes", %{}) |> response(401)
  end

  test "malformed IDs, feedback scores, and artifact hashes are refused", %{
    conn: conn,
    token: token
  } do
    zero_id =
      conn
      |> authenticated(token)
      |> post(~p"/api/telemetry/feedback", %{
        trace_id: String.duplicate("0", 32),
        name: "rating",
        source_kind: "human",
        idempotency_key: "zero-feedback"
      })
      |> json_response(422)

    assert zero_id["error"]["type"] == "invalid_request"
    assert zero_id["error"]["details"]["fields"]["trace_id"] == ["must not be all zero"]
    assert zero_id["error"]["message"] =~ "trace_id must not be all zero"

    bad_score =
      build_conn()
      |> authenticated(token)
      |> post(~p"/api/telemetry/feedback", %{
        trace_id: @trace_id,
        name: "rating",
        score: "not-a-number",
        source_kind: "human",
        idempotency_key: "bad-feedback"
      })
      |> json_response(422)

    assert bad_score["error"]["details"]["fields"]["score"] == ["must be a number"]

    artifact =
      build_conn()
      |> authenticated(token)
      |> post(~p"/api/telemetry/artifacts", %{
        trace_id: @trace_id,
        name: "answer",
        kind: "document",
        content_sha256: "bad",
        idempotency_key: "bad-artifact"
      })
      |> json_response(422)

    assert [hash_message] = artifact["error"]["details"]["fields"]["content_sha256"]
    assert hash_message =~ "64-character"
  end

  defp authenticated(conn, token),
    do: Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> token)

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"
end
