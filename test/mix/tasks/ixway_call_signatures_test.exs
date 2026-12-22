defmodule Mix.Tasks.Ixway.CallSignaturesTest do
  @moduledoc """
  The repair path for blocks stored before call signatures existed.

  What this has to get right is that the backfill agrees with the walk. A
  signature recomputed from retained content that differed from the one the
  walk mints would split identical calls into two groups — the detector would
  report nothing and look healthy, which is the failure mode worth a test.
  """

  use Ixway.DataCase, async: false

  import ExUnit.CaptureIO

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.{Blocks, ContentBlock}
  alias Ixway.Observe.Blocks.Store
  alias Mix.Tasks.Ixway.CallSignatures

  setup do
    oban = Application.get_env(:ixway, Oban, [])
    on_exit(fn -> Application.put_env(:ixway, Oban, oban) end)
    :ok
  end

  defp seed!(store_content?) do
    body = %{
      "model" => "sig-test",
      "messages" => [
        %{
          "role" => "assistant",
          "content" => [
            %{"type" => "tool_use", "id" => "call_1", "name" => "read", "input" => %{"p" => "a"}}
          ]
        },
        %{
          "role" => "user",
          "content" => [%{"type" => "tool_result", "tool_use_id" => "call_1", "content" => "x"}]
        }
      ]
    }

    blocks = Blocks.walk(body)
    Store.put(seed_request!(blocks), blocks, store_content?)
    blocks
  end

  # `Store.put/3` writes `request_blocks`, which has a foreign key, so the
  # cheapest honest seed is a real request row. Going around the store instead
  # would test a copy of its row builder rather than the store's own output,
  # which is the thing the backfill has to agree with.
  defp seed_request!(blocks) do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()
    {:ok, key, _token} = Keys.create_key(%{name: "sig-#{System.unique_integer([:positive])}"})

    row =
      Map.merge(Store.request_fields(blocks), %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "sig-test",
        session_source: "client_header",
        resolved_model: "sig-test",
        ingress_dialect: "anthropic",
        status: "ok",
        requested_at: now,
        completed_at: now,
        request_class: "main",
        class_method: "default",
        class_confidence: "medium",
        in_thread: true,
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, id),
        chain_id: "sig-test",
        chain_seq: System.unique_integer([:positive, :monotonic]),
        row_hash: :crypto.hash(:sha256, "sig-row-" <> id),
        hash_version: 1,
        inserted_at: now
      })

    Repo.insert_all("gateway_requests", [row])
    id
  end

  defp signatures do
    Repo.all(
      from c in ContentBlock,
        where: c.block_type in ["tool_use", "tool_result"],
        select: {c.block_type, c.call_sha256}
    )
    |> Map.new()
  end

  test "restores exactly the signature the walk would have minted" do
    blocks = seed!(true)

    minted = for b <- blocks, b.call_sha256, into: %{}, do: {b.block_type, b.call_sha256}
    assert map_size(minted) == 2

    # The state of every deployment that accreted before the column existed.
    Repo.update_all(from(c in ContentBlock), set: [call_sha256: nil])

    assert capture_io(fn -> CallSignatures.run(["--dry-run"]) end) =~
             "2 unsigned tool block(s) would be signed"

    assert signatures() == %{"tool_use" => nil, "tool_result" => nil}

    assert capture_io(fn -> CallSignatures.run([]) end) =~ "signed 2 tool block(s)"

    # The whole point: byte-identical to the walk's answer, or identical calls
    # would land in two groups and the detector would report a clean plane.
    assert signatures() == minted
  end

  test "is idempotent, and a second run writes nothing" do
    seed!(true)
    Repo.update_all(from(c in ContentBlock), set: [call_sha256: nil])

    capture_io(fn -> CallSignatures.run([]) end)
    signed = signatures()

    assert capture_io(fn -> CallSignatures.run([]) end) =~ "signed 0 tool block(s)"
    assert signatures() == signed
  end

  test "names the blocks it cannot sign rather than reporting a clean run" do
    seed!(false)
    Repo.update_all(from(c in ContentBlock), set: [call_sha256: nil])

    # No retained content, so no signature is recoverable. Reporting "signed 0"
    # alone would read as nothing to do; the coverage gap is what says how much
    # of the traffic the findings speak for.
    output = capture_io(fn -> CallSignatures.run([]) end)

    assert output =~ "signed 0 tool block(s)"
    assert output =~ "2 tool block(s) have no retained content"
    assert signatures() == %{"tool_use" => nil, "tool_result" => nil}
  end
end
