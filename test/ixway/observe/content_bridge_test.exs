defmodule Ixway.Observe.ContentBridgeTest do
  @moduledoc """
  Content bridging closes a gap in derivation: a request that prefix-extends nothing
  can still be *carrying* an earlier response, and that is content evidence
  about the conversation rather than a claim about the client.

  The scenario here is the one ADR-0007 describes — a compaction's output
  becoming the next request's input — built deliberately rather than taken
  from the reference corpus, because the corpus turns out not to contain one.
  See `Ixway.Observe.IdentityTest`'s `GROUND TRUTH` case for that measurement.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe
  alias Ixway.Observe.{ContentBridge, Derive, Envelope, RequestRecord}

  @model "bridge-test-model"

  # Comfortably over `min_bridge_chars/0`, and the shape a compaction summary
  # has: long enough that its recurrence is not a coincidence.
  @summary String.duplicate("the conversation so far, summarized at length. ", 20)

  setup do
    on_exit(fn -> Observe.sync() end)
    {:ok, key, _token} = Keys.create_key(%{name: "bridge-#{System.unique_integer([:positive])}"})
    %{key: key}
  end

  defp settle!(key, messages, response_text, opts) do
    at = Keyword.fetch!(opts, :at)

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: at,
      completed_at: at,
      status: :ok,
      http_status: 200,
      stream: false,
      key: key,
      requested_model: @model,
      resolved_model: @model,
      backend_id: "bridge-backend",
      usage_override: %{"input_tokens" => 500, "output_tokens" => 100},
      # No asserted session id anywhere: this is the headerless case, which is
      # the only one where content bridging changes an outcome.
      session: %{id: nil, agent_id: nil, parent: nil, source: "generated"},
      request_body: Jason.encode!(%{"model" => @model, "messages" => messages}),
      response_body:
        Jason.encode!(%{
          "type" => "message",
          "role" => "assistant",
          "model" => @model,
          "content" => [%{"type" => "text", "text" => response_text}],
          "usage" => %{"input_tokens" => 500, "output_tokens" => 100}
        }),
      egress_path: :passthrough
    })
  end

  defp derive_all! do
    Observe.sync()

    Repo.all(from r in RequestRecord, order_by: r.requested_at, select: type(r.id, Ecto.UUID))
    |> Enum.each(&Derive.perform(%Oban.Job{args: %{"request_id" => &1}}))
  end

  defp rows do
    Repo.all(from r in RequestRecord, order_by: r.requested_at)
  end

  defp user(text), do: %{"role" => "user", "content" => text}
  defp assistant(text), do: %{"role" => "assistant", "content" => text}

  describe "a response carried into a prompt whose prefix broke" do
    test "bridges the two into one session with no header at all", %{key: key} do
      now = DateTime.utc_now()

      settle!(key, [user("the original conversation opener")], @summary,
        at: DateTime.add(now, -60, :second)
      )

      # The turn after a toolset change: the prefix chain broke, so this is a
      # root by every measure the prefix graph has, but the previous reply is
      # still in the history — and that reply is content evidence about which
      # conversation this is.
      settle!(
        key,
        [user("a different opener entirely"), assistant(@summary), user("carry on")],
        "carrying on",
        at: now
      )

      derive_all!()
      [first, continuation] = rows()

      assert continuation.prefix_parent_id == nil, "the continuation must be a prefix root"
      assert continuation.session_method == "content_bridged"
      assert continuation.derived_session_id == first.derived_session_id

      assert Repo.aggregate(from(s in "sessions"), :count) == 1
    end

    test "a reply too short to be distinctive is ignored", %{key: key} do
      now = DateTime.utc_now()

      settle!(key, [user("anything")], "ok", at: DateTime.add(now, -60, :second))
      settle!(key, [user("unrelated"), assistant("ok"), user("more")], "sure", at: now)

      derive_all!()
      [_first, second] = rows()

      # "ok" recurs across unrelated conversations all day. Bridging on it
      # would merge strangers.
      assert second.session_method == "opened"
    end

    test "a summary replayed as a user message does not bridge", %{key: key} do
      now = DateTime.utc_now()

      settle!(key, [user("summarize this")], @summary, at: DateTime.add(now, -60, :second))
      # This is what a compaction wrapper actually produces, and it is the
      # limit of the mechanism: a block's hash covers its role, so the same
      # text in a user message is different content. Pinned rather than
      # wished away — ADR-0007's framing implies this case works, and it does
      # not.
      settle!(key, [user(@summary)], "carrying on", at: now)

      derive_all!()
      [_first, second] = rows()

      assert second.session_method == "opened"
    end
  end

  describe "what the finder will not match" do
    test "an earlier request's input, however large", %{key: key} do
      now = DateTime.utc_now()

      # Both prompts carry the same large block, and neither response does.
      # The prefix graph is the right tool for input-to-input comparison —
      # it has ordering and position — and answering the same question worse
      # here would only offer a way to disagree with it.
      settle!(key, [user(@summary <> " first")], "reply one", at: DateTime.add(now, -60, :second))

      settle!(key, [user(@summary <> " second")], "reply two", at: now)

      derive_all!()
      [_first, second] = rows()

      assert ContentBridge.find(%{
               id: second.id,
               requested_at: second.requested_at,
               virtual_key_id: second.virtual_key_id
             }) == nil
    end

    test "a response from a different tenant's key", %{key: key} do
      {:ok, other, _token} =
        Keys.create_key(%{name: "bridge-other-#{System.unique_integer([:positive])}"})

      now = DateTime.utc_now()

      settle!(other, [user("summarize")], @summary, at: DateTime.add(now, -60, :second))
      settle!(key, [user("mine"), assistant(@summary), user("carry on")], "ok", at: now)

      derive_all!()
      [_theirs, ours] = rows()

      # Two tenants cannot share a conversation, however identical the bytes.
      assert ours.session_method == "opened"
      assert Repo.aggregate(from(s in "sessions"), :count) == 2
    end

    test "a response that arrived later", %{key: key} do
      now = DateTime.utc_now()

      settle!(key, [user("a"), assistant(@summary), user("b")], "carrying on",
        at: DateTime.add(now, -60, :second)
      )

      settle!(key, [user("summarize")], @summary, at: now)

      derive_all!()
      [first, _second] = rows()

      # The bridge points backwards in time or not at all; a conversation
      # cannot be joined to its own future.
      assert first.session_method == "opened"
    end
  end
end
