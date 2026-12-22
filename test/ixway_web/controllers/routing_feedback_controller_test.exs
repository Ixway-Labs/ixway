defmodule IxwayWeb.RoutingFeedbackControllerTest do
  @moduledoc """
  `POST /v1/ixway/feedback` (ADR-0085 decisions 5 and 6), driven through the
  **endpoint** rather than the router.

  That is the whole point of the endpoint calls here: `/v1/ixway/*` is the
  first `/v1` path `IxwayWeb.Plugs.Gateway` does not claim, and the plug sits
  in front of the router. A test that posted through the router alone would
  pass while every real request 404'd in the plug, which is the failure
  decision 6 exists to prevent.

  Unique tokens do not isolate the deployment-wide authority advisory lock
  taken during key publication. The outer SQL sandbox transaction retains it
  until test teardown, so these tests run serially. Feedback rows remain
  isolated by the sandbox.
  """

  use IxwayWeb.ConnCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Gateway.RateLimit
  alias Ixway.Observe.RoutingFeedbackRecord
  alias Ixway.Repo

  setup %{conn: conn} do
    {:ok, key, token} = Keys.create_key(%{name: "fb-#{System.unique_integer([:positive])}"})

    {:ok,
     conn: put_req_header(conn, "content-type", "application/json"),
     key: key,
     token: token,
     decision_id: Ecto.UUID.generate()}
  end

  describe "recording an outcome" do
    test "a new outcome answers 202 and writes one row", ctx do
      conn = post_feedback(ctx, %{decision_id: ctx.decision_id, outcome: "success"})

      assert json_response(conn, 202) == %{"data" => %{"status" => "recorded"}}

      assert [row] = Repo.all(RoutingFeedbackRecord)
      assert row.decision_id == ctx.decision_id
      assert row.virtual_key_id == ctx.key.id
      assert row.outcome == "success"
      # ADR-0085 decision 5: `human` unless the client says otherwise.
      assert row.source_kind == "human"
      assert row.received_at
    end

    test "the optional fields are stored as given", ctx do
      post_feedback(ctx, %{
        decision_id: ctx.decision_id,
        outcome: "partial",
        label: "half the tests",
        comment: "it edited the right file and broke the neighbour",
        source: "model_judge"
      })

      assert [row] = Repo.all(RoutingFeedbackRecord)
      assert row.label == "half the tests"
      assert row.comment =~ "broke the neighbour"
      assert row.source_kind == "model_judge"
    end

    test "a decision that has not settled yet is still accepted", ctx do
      # Settlement batches. Refusing an id the batcher has not committed would
      # refuse legitimate feedback for a reason the client cannot see.
      conn = post_feedback(ctx, %{decision_id: Ecto.UUID.generate(), outcome: "failure"})
      assert json_response(conn, 202)
    end

    test "two outcomes with no idempotency key are two rows", ctx do
      post_feedback(ctx, %{decision_id: ctx.decision_id, outcome: "success"})
      post_feedback(ctx, %{decision_id: ctx.decision_id, outcome: "success"})

      assert Repo.aggregate(RoutingFeedbackRecord, :count) == 2
    end
  end

  describe "idempotency" do
    test "a repeated key under the same virtual key answers 200 duplicate", ctx do
      body = %{
        decision_id: ctx.decision_id,
        outcome: "success",
        idempotency_key: "turn-17"
      }

      assert json_response(post_feedback(ctx, body), 202)

      assert json_response(post_feedback(ctx, body), 200) == %{
               "data" => %{"status" => "duplicate"}
             }

      assert Repo.aggregate(RoutingFeedbackRecord, :count) == 1
    end

    test "the same key under a different virtual key is a different row", ctx do
      {:ok, _other, other_token} =
        Keys.create_key(%{name: "fb-other-#{System.unique_integer([:positive])}"})

      body = %{decision_id: ctx.decision_id, outcome: "success", idempotency_key: "turn-17"}

      assert json_response(post_feedback(ctx, body), 202)
      assert json_response(post_feedback(%{ctx | token: other_token}, body), 202)

      assert Repo.aggregate(RoutingFeedbackRecord, :count) == 2
    end
  end

  describe "validation" do
    test "a missing decision_id names that field", ctx do
      conn = post_feedback(ctx, %{outcome: "success"})

      assert %{"error" => %{"type" => "invalid_request", "message" => message} = error} =
               json_response(conn, 422)

      assert error["details"]["fields"]["decision_id"] == ["is required"]
      assert message =~ "decision_id is required"
    end

    test "a decision_id that is not a UUID names that field", ctx do
      conn = post_feedback(ctx, %{decision_id: "not-a-uuid", outcome: "success"})

      assert [message] = fields(conn)["decision_id"]
      assert message =~ "UUID"
    end

    test "an outcome outside the vocabulary names that field", ctx do
      conn = post_feedback(ctx, %{decision_id: ctx.decision_id, outcome: "great"})

      assert [message] = fields(conn)["outcome"]
      assert message =~ "success"
    end

    test "an unknown source names that field", ctx do
      conn =
        post_feedback(ctx, %{
          decision_id: ctx.decision_id,
          outcome: "success",
          source: "vibes"
        })

      assert [_message] = fields(conn)["source"]
    end

    test "an over-long label and comment are refused rather than truncated", ctx do
      conn =
        post_feedback(ctx, %{
          decision_id: ctx.decision_id,
          outcome: "success",
          label: String.duplicate("x", 129),
          comment: String.duplicate("y", 2_049)
        })

      assert %{"label" => [label], "comment" => [comment]} = fields(conn)
      assert label =~ "128 bytes"
      assert comment =~ "2048 bytes"
    end

    test "every failing field is named at once", ctx do
      conn = post_feedback(ctx, %{outcome: "great", source: "vibes"})

      assert Map.keys(fields(conn)) |> Enum.sort() == ["decision_id", "outcome", "source"]
    end

    test "a refused body writes nothing", ctx do
      post_feedback(ctx, %{outcome: "great"})
      assert Repo.aggregate(RoutingFeedbackRecord, :count) == 0
    end
  end

  describe "authentication" do
    test "no credential is 401 JSON", %{conn: conn} do
      conn =
        post(conn, "/v1/ixway/feedback", Jason.encode!(%{decision_id: Ecto.UUID.generate()}))

      assert %{"error" => %{"type" => "unauthorized", "message" => message}} =
               json_response(conn, 401)

      assert message =~ "x-ixway-key"
    end

    test "an unknown token is 401", ctx do
      conn = post_feedback(%{ctx | token: "ixk_nope"}, %{outcome: "success"})
      assert %{"error" => %{"type" => "unauthorized"}} = json_response(conn, 401)
    end

    test "each of the three credential headers authenticates", ctx do
      for header <- ["x-ixway-key", "x-api-key"] do
        conn =
          ctx.conn
          |> put_req_header(header, ctx.token)
          |> post(
            "/v1/ixway/feedback",
            Jason.encode!(%{decision_id: Ecto.UUID.generate(), outcome: "success"})
          )

        assert json_response(conn, 202)
      end

      conn =
        ctx.conn
        |> put_req_header("authorization", "Bearer " <> ctx.token)
        |> post(
          "/v1/ixway/feedback",
          Jason.encode!(%{decision_id: Ecto.UUID.generate(), outcome: "success"})
        )

      assert json_response(conn, 202)
    end
  end

  describe "admission" do
    test "exhausted per-key RPM answers JSON 429 and writes no additional row", ctx do
      {:ok, limited_key, limited_token} =
        Keys.create_key(%{
          name: "fb-limited-#{System.unique_integer([:positive])}",
          rpm_limit: 1
        })

      limited = %{ctx | key: limited_key, token: limited_token}

      assert json_response(
               post_feedback(limited, %{decision_id: ctx.decision_id, outcome: "success"}),
               202
             )

      rejected =
        post_feedback(limited, %{decision_id: Ecto.UUID.generate(), outcome: "failure"})

      assert get_resp_header(rejected, "retry-after") != []

      # ixway's own envelope: no Anthropic `type` wrapper (ADR-0136), and the
      # type clients already matched on.
      body = json_response(rejected, 429)
      assert Map.keys(body) == ["error"]
      assert %{"type" => "rate_limit_error", "message" => message} = body["error"]
      assert message =~ "Nothing was recorded"

      assert Repo.aggregate(RoutingFeedbackRecord, :count) == 1
    end

    test "feedback and model traffic use independent RPM buckets", ctx do
      {:ok, key, token} =
        Keys.create_key(%{
          name: "fb-independent-#{System.unique_integer([:positive])}",
          rpm_limit: 1_000
        })

      now = DateTime.utc_now()
      window = RateLimit.window_key(now)
      :ok = RateLimit.apply_delta(:rpm, key.id, window, 61)

      assert json_response(
               post_feedback(%{ctx | key: key, token: token}, %{
                 decision_id: ctx.decision_id,
                 outcome: "success"
               }),
               202
             )

      assert RateLimit.counters(key.id, window).rpm == 61
      assert RateLimit.counters(key.id <> ":feedback", window).rpm == 1
    end
  end

  describe "the reserved prefix (ADR-0085 decision 6)" do
    test "an unserved path under it answers JSON, never HTML", %{conn: conn} do
      conn = get(conn, "/v1/ixway/anything-else")

      assert response_content_type(conn, :json)

      assert %{"error" => %{"type" => "not_found", "message" => message}} =
               json_response(conn, 404)

      assert message =~ "GET /v1/ixway/anything-else"
    end

    test "the prefix root itself answers JSON too", %{conn: conn} do
      assert %{"error" => %{"type" => "not_found"}} =
               conn |> get("/v1/ixway") |> json_response(404)
    end

    test "an unserved path under it is JSON even for a client asking for HTML", %{conn: conn} do
      conn =
        conn
        |> put_req_header("accept", "text/html")
        |> get("/v1/ixway/anything-else")

      assert response_content_type(conn, :json)
      refute conn.resp_body =~ "<html"
    end

    test "the gateway still claims every other /v1 path", %{conn: conn} do
      # The carve-out is one prefix, not a hole in the gateway's claim.
      conn = get(conn, "/v1/not-ixway")

      assert %{"error" => %{"type" => "not_found_error"}} = json_response(conn, 404)
      assert conn.halted
    end

    test "a noncanonical case variant is claimed by the gateway and answers JSON", ctx do
      conn =
        ctx.conn
        |> put_req_header("x-ixway-key", ctx.token)
        |> post(
          "/V1/ixway/feedback",
          Jason.encode!(%{decision_id: Ecto.UUID.generate(), outcome: "success"})
        )

      assert response_content_type(conn, :json)
      assert conn.halted
      assert %{"error" => %{"type" => "not_found_error"}} = json_response(conn, 404)
    end
  end

  defp fields(conn) do
    assert %{"error" => %{"type" => "invalid_request", "details" => %{"fields" => fields}}} =
             json_response(conn, 422)

    fields
  end

  defp post_feedback(%{conn: conn, token: token}, body) do
    conn
    |> put_req_header("x-ixway-key", token)
    |> post("/v1/ixway/feedback", Jason.encode!(body))
  end
end
