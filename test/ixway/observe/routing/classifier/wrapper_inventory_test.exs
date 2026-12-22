defmodule Ixway.Observe.Routing.Classifier.WrapperInventoryTest do
  use Ixway.DataCase, async: true

  alias Ixway.Observe.{Agent, ContentBlock, Message, MessageBlock, Session}
  alias Ixway.Observe.Routing.Classifier.WrapperInventory

  test "counts only leading tags on each stored opening user text block without reporting text" do
    seed_opening("  <system-reminder>private instructions</system-reminder>")
    seed_opening("<system-reminder>another secret</system-reminder>")
    seed_opening("ordinary user request")
    seed_opening(nil)

    notes = WrapperInventory.notes()

    assert {:note,
            "wrapper inventory coverage: 3 known, 1 unknown opening user text block(s); newest sample complete"} in notes

    assert {:note, "wrapper inventory tag <system-reminder>: 2"} in notes
    refute Enum.any?(notes, fn {_kind, text} -> text =~ "private" or text =~ "secret" end)
  end

  test "does not treat a tag after user text as a wrapper candidate" do
    seed_opening("please explain <system-reminder>this literal</system-reminder>")

    assert [
             {:note,
              "wrapper inventory coverage: 1 known, 0 unknown opening user text block(s); newest sample complete"}
           ] = WrapperInventory.notes()
  end

  test "scopes the sampled opening blocks to the audit window" do
    seed_opening("<recent-wrapper>current</recent-wrapper>", inserted_at: DateTime.utc_now())

    seed_opening("<old-wrapper>historic</old-wrapper>",
      inserted_at: ~U[2026-01-01 00:00:00.000000Z]
    )

    notes = WrapperInventory.notes(~U[2026-09-01 00:00:00.000000Z])

    assert {:note, "wrapper inventory tag <recent-wrapper>: 1"} in notes
    refute Enum.any?(notes, fn {_kind, text} -> text =~ "old-wrapper" end)
  end

  test "the exact cap is complete, and one older block makes the newest sample capped" do
    cap = WrapperInventory.sample_cap()
    oldest = ~U[2026-01-01 00:00:00.000000Z]

    # Keep the production cap and real joins. Batch the bulk fixture into
    # five inserts rather than thousands of round trips.
    seed_openings(
      for offset <- 1..(cap - 1) do
        {"<old-wrapper>historic</old-wrapper>", DateTime.add(oldest, offset, :second)}
      end
    )

    seed_opening("<new-wrapper>current</new-wrapper>",
      inserted_at: ~U[2026-09-09 00:00:00.000000Z]
    )

    tags = [
      {:note, "wrapper inventory tag <old-wrapper>: #{cap - 1}"},
      {:note, "wrapper inventory tag <new-wrapper>: 1"}
    ]

    assert WrapperInventory.notes() ==
             [
               {:note,
                "wrapper inventory coverage: #{cap} known, 0 unknown opening user text block(s); newest sample complete"}
               | tags
             ]

    seed_opening("<omitted-wrapper>must not be sampled</omitted-wrapper>", inserted_at: oldest)

    assert WrapperInventory.notes() ==
             [
               {:note,
                "wrapper inventory coverage: #{cap} known, 0 unknown opening user text block(s); " <>
                  "newest #{cap} sampled (capped; older opening blocks omitted)"}
               | tags
             ]
  end

  defp seed_opening(text, opts \\ []) do
    now = Keyword.get(opts, :inserted_at, DateTime.utc_now())
    seed_openings([{text, now}])
  end

  defp seed_openings(openings) do
    rows = Enum.map(openings, fn {text, now} -> opening_rows(text, now) end)

    for schema <- [Session, Agent, Message, ContentBlock, MessageBlock] do
      assert {count, nil} = Repo.insert_all(schema, Enum.map(rows, &Map.fetch!(&1, schema)))
      assert count == length(openings)
    end
  end

  defp opening_rows(text, now) do
    session_id = Ecto.UUID.generate()
    agent_id = Ecto.UUID.generate()
    message_id = Ecto.UUID.generate()
    hash = :crypto.strong_rand_bytes(32)

    %{
      Session => %{
        id: session_id,
        source: "client_header",
        started_at: now,
        last_seen_at: now,
        inserted_at: now,
        updated_at: now
      },
      Agent => %{
        id: agent_id,
        session_id: session_id,
        kind: "main",
        first_seen_at: now,
        last_seen_at: now,
        inserted_at: now,
        updated_at: now
      },
      Message => %{
        id: message_id,
        agent_id: agent_id,
        identity: :crypto.strong_rand_bytes(32),
        role: "user",
        seq: 0,
        turn_id: message_id,
        turn_boundary: true,
        provenance: "client",
        inserted_at: now
      },
      ContentBlock => %{
        hash: hash,
        block_hash_version: 1,
        block_type: "text",
        section: "messages",
        role: "user",
        char_len: if(text, do: String.length(text), else: 0),
        byte_len: if(text, do: byte_size(text), else: 0),
        content: if(text, do: Jason.encode!(%{"type" => "text", "text" => text})),
        content_omitted: is_nil(text),
        first_seen_at: now
      },
      MessageBlock => %{
        message_id: message_id,
        position: 0,
        block_hash: hash,
        prefix_visible: true
      }
    }
  end
end
