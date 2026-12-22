defmodule Ixway.Observe.UsageReceiptsTest do
  use Ixway.DataCase, async: false
  import Ixway.ManagementFixtures
  alias Ixway.Gateway.Keys
  alias Ixway.Management.{Canonical, Usage}
  alias Ixway.Observe.{Envelope, Progress, Retention, Settlement, UsageReceipts, Writer}

  setup do
    previous = Application.get_env(:ixway, UsageReceipts)
    Application.put_env(:ixway, UsageReceipts, enabled: true)

    on_exit(fn ->
      Ixway.Observe.sync()

      if previous,
        do: Application.put_env(:ixway, UsageReceipts, previous),
        else: Application.delete_env(:ixway, UsageReceipts)
    end)

    :ok
  end

  test "real writer commits one payload-free receipt with each new ledger row" do
    {:ok, key, _} = Keys.create_key_system(%{name: "usage receipt"})
    user = Ecto.UUID.generate()
    # Snapshot belongs to the authenticated key carried by the envelope, never
    # the untrusted attribution embedded in the body or session.
    key = %{key | owner_user_id: user, custody_kind: "personal"}
    id = Ecto.UUID.generate()

    request = %Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      key: key,
      requested_model: "unknown",
      resolved_model: "unknown",
      request_body: Jason.encode!(%{model: "unknown", messages: [], user: "forged"}),
      response_body: "{}",
      request_ids: %{ours: id, usage_permit: %{"grant" => "opaque"}},
      usage_override: %{
        "input_tokens" => 10,
        "cache_read_tokens" => 90,
        "output_tokens" => 4,
        "input_includes_cached" => false,
        "usage_complete" => true
      }
    }

    settlement = Settlement.prepare(request)

    for _ <- 1..2 do
      Progress.accept()
      assert :ok = Writer.commit([settlement])
    end

    assert [%{"payload" => payload, "digest" => digest}] = UsageReceipts.pending()
    assert payload["id"] == id
    assert payload["user_id"] == user
    assert payload["input_tokens"] == 100
    assert payload["output_tokens"] == 4
    assert payload["complete"]
    assert payload["permit"] == %{"grant" => "opaque"}
    assert digest == Base.encode16(Canonical.digest(payload), case: :lower)
    refute Jason.encode!(payload) =~ "forged"
    assert Repo.query!("SELECT count(*) FROM usage_receipts").rows == [[1]]
  end

  test "incomplete usage stays incomplete and cache tokens already included are not added twice" do
    now = DateTime.utc_now()

    envelope = %Envelope{
      ingress_dialect: :openai,
      method: "POST",
      path: "/v1/chat/completions",
      requested_at: now,
      status: :client_cancelled
    }

    row = %{id: Ecto.UUID.bingenerate(), row_hash: :crypto.strong_rand_bytes(32)}

    usage = %{
      "input_tokens" => 100,
      "cache_read_tokens" => 90,
      "input_includes_cached" => true,
      "output_tokens" => 0,
      "usage_complete" => false
    }

    payload = UsageReceipts.payload(%{envelope: envelope, usage: usage}, row)
    assert payload["input_tokens"] == 100
    refute payload["complete"]
    payload = UsageReceipts.payload(%{envelope: envelope, usage: nil}, row)
    assert payload["input_tokens"] == nil
    refute payload["complete"]
  end

  test "acknowledgments are installation scoped, digest bound, atomic and retryable" do
    f = bound_fixture()
    id = Ecto.UUID.generate()
    digest = :crypto.strong_rand_bytes(32)

    Repo.insert_all("usage_receipts", [
      %{
        id: Ecto.UUID.dump!(id),
        payload: %{"id" => id},
        digest: digest,
        inserted_at: DateTime.utc_now()
      }
    ])

    assert {:error, :unauthenticated} = Usage.pending(assertion(f))
    assert {:ok, %{"receipts" => [_]}} = Usage.pending(assertion(f, %{"scope" => ["usage:read"]}))
    receipt = %{"id" => id, "digest" => Base.encode16(digest, case: :lower)}

    payload = %{
      "operation_id" => Ecto.UUID.generate(),
      "receipts" => [receipt, %{receipt | "id" => Ecto.UUID.generate()}]
    }

    assert {:error, :invalid_input} = Usage.acknowledge(token(f, payload), payload)
    assert length(UsageReceipts.pending()) == 1
    payload = %{payload | "operation_id" => Ecto.UUID.generate(), "receipts" => [receipt]}
    assert {:ok, result} = Usage.acknowledge(token(f, payload), payload)
    assert {:ok, ^result} = Usage.acknowledge(token(f, payload), payload)
    assert UsageReceipts.pending() == []
    assert Repo.query!("SELECT count(*) FROM usage_receipts").rows == [[1]]
  end

  test "retention drains multiple batches and preserves pending and recent receipts" do
    now = DateTime.utc_now()

    rows =
      for acknowledged_at <- [nil, now | List.duplicate(DateTime.add(now, -31, :day), 501)] do
        %{
          id: Ecto.UUID.dump!(Ecto.UUID.generate()),
          payload: %{},
          digest: :crypto.strong_rand_bytes(32),
          inserted_at: DateTime.add(now, -32, :day),
          acknowledged_at: acknowledged_at
        }
      end

    Repo.insert_all("usage_receipts", rows)

    assert Retention.prune_usage_receipts(deadline: System.monotonic_time(:millisecond)) == 0

    assert Retention.prune_usage_receipts(batch_size: 100) == 501
    assert UsageReceipts.prune() == 0

    assert Repo.query!("SELECT count(*), count(acknowledged_at) FROM usage_receipts").rows == [
             [2, 1]
           ]
  end

  defp token(f, payload) do
    assertion(f, %{
      "scope" => ["usage:write"],
      "jti" => payload["operation_id"],
      "operation" => "usage.acknowledge",
      "request_sha256" => Base.encode16(Canonical.digest(payload), case: :lower)
    })
  end
end
