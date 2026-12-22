defmodule Ixway.Observe.CompletionsAccretionTest do
  @moduledoc """
  A `/v1/completions` prompt accretes into a thread (ADR-0036).

  The defect these cover: `Accretion.do_accrete/2` read `body["messages"]`,
  got `[]` from a legacy completions body, wrote an empty thread and marked
  the request accreted. 805 requests on an early deployment kept their
  spend and their usage while every reader that walks threads — turn
  attribution, the session views, the purpose split — could not place them.

  The end-to-end shape matters more than the parser does, and it is why these
  seed blocks the way settlement does rather than calling accretion alone:
  `message_blocks.block_hash` references `content_blocks(hash)`, so
  reconstruction is only legal if `Blocks.walk/1` wrote those exact rows from
  the same body. A test that stubbed the block store would pass while
  production hit a foreign key violation.
  """

  use Ixway.DataCase, async: true

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.{Accretion, Blocks, Message}
  alias Ixway.Observe.Blocks.Store

  @rendered "<|im_start|>system\nbe brief<|im_end|>\n" <>
              "<|im_start|>user\nwhat is 5!<|im_end|>\n<|im_start|>assistant\n"

  describe "a rendered ChatML prompt" do
    test "accretes the messages it encodes, marked as reconstructed" do
      id = seed(@rendered)

      request = Accretion.load_for_accretion(id)
      assert {:ok, 2} = Accretion.accrete(request, request.body)

      rows = thread(id)

      assert Enum.map(rows, & &1.role) == ["system", "user"]
      assert Enum.map(rows, & &1.provenance) == ["template", "template"]

      # The user message opens a turn, which is the whole point: a turn is
      # what carries a label and what spend attaches to.
      assert Enum.map(rows, & &1.turn_boundary) == [false, true]
    end
  end

  describe "an unrecognised prompt" do
    test "accretes as one message, never zero" do
      id = seed("You are a helpful assistant. " |> String.duplicate(20))

      request = Accretion.load_for_accretion(id)
      assert {:ok, 1} = Accretion.accrete(request, request.body)

      assert [%{provenance: "prompt", role: "user"}] = thread(id)
    end
  end

  describe "a body that states messages" do
    test "is still recorded as the client's own thread" do
      id =
        seed(nil, %{
          "model" => "m",
          "messages" => [%{"role" => "user", "content" => "hi"}]
        })

      request = Accretion.load_for_accretion(id)
      assert {:ok, 1} = Accretion.accrete(request, request.body)

      assert [%{provenance: "client"}] = thread(id)
    end
  end

  # The request's thread, however accretion recorded it (ADR-0144).
  defp thread(id) do
    ids = id |> Accretion.thread_rows() |> Enum.map(& &1.id)

    rows =
      Repo.all(
        from m in Message,
          where: m.id in ^ids,
          select:
            {m.id, %{role: m.role, provenance: m.provenance, turn_boundary: m.turn_boundary}}
      )
      |> Map.new()

    Enum.map(ids, &Map.fetch!(rows, &1))
  end

  defp seed(prompt, body \\ nil) do
    body = body || %{"model" => "m", "prompt" => prompt}
    blocks = Blocks.walk(body)
    id = Ecto.UUID.generate()
    session_id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    # Accretion uses the stored key reference without authenticating the key.
    {key_changeset, _token} =
      Keys.prepare_key(%{name: "compl-#{System.unique_integer([:positive])}"})

    key = Repo.insert!(key_changeset)

    Repo.insert_all("sessions", [
      %{
        id: Ecto.UUID.dump!(session_id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        source: "client_header",
        started_at: now,
        last_seen_at: now,
        request_count: 1,
        inserted_at: now,
        updated_at: now
      }
    ])

    row =
      Map.merge(Store.request_fields(blocks), %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "completions-#{System.unique_integer([:positive])}",
        session_source: "client_header",
        derived_session_id: Ecto.UUID.dump!(session_id),
        resolved_model: "m",
        status: "ok",
        requested_at: now,
        completed_at: now,
        total_input_tokens: 100,
        usage: %{"input_tokens" => 100, "output_tokens" => 10},
        request_class: "main",
        class_method: "structural",
        class_confidence: "high",
        in_thread: true,
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, id),
        chain_id: "compl-test",
        chain_seq: System.unique_integer([:positive, :monotonic]),
        row_hash: :crypto.hash(:sha256, "compl-row-" <> id),
        hash_version: 1,
        inserted_at: now
      })

    Repo.insert_all("gateway_requests", [row])
    Store.put(id, blocks, false)

    Repo.insert_all("raw_captures", [
      %{
        id: Ecto.UUID.bingenerate(),
        gateway_request_id: Ecto.UUID.dump!(id),
        method: "POST",
        path: "/v1/completions",
        request_body: Jason.encode!(body),
        chunk_timings: [],
        inserted_at: now
      }
    ])

    id
  end
end
