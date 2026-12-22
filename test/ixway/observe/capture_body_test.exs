defmodule Ixway.Observe.CaptureBodyTest do
  @moduledoc """
  A captured request body is stored as content-addressed chunks (ADR-0144).

  Each turn replays the conversation before it, so storing the body whole
  stored the conversation again on every turn. Chunked, a turn stores only
  the chunks no earlier capture carried — and a reader still gets the bytes
  back exactly, because ADR-0008 holds bodies byte-verbatim.
  """

  use Ixway.DataCase, async: true

  alias Ixway.Observe.CaptureBody

  @session "cc-2.1.332-subagent-compaction"

  defp body(seq),
    do: @session |> Ixway.SessionFixture.exchange(seq) |> Map.fetch!(:request) |> Jason.encode!()

  describe "chunks/1" do
    test "concatenate back to the body, byte for byte" do
      for seq <- [1, 3, 5, 9, 15] do
        body = body(seq)
        chunks = CaptureBody.chunks(body)

        assert chunks |> Enum.map(&elem(&1, 1)) |> IO.iodata_to_binary() == body
        assert Enum.all?(chunks, fn {hash, bytes} -> hash == :crypto.hash(:sha256, bytes) end)
      end
    end

    # 010 and 011 are consecutive turns of one subagent; the corpus
    # interleaves several agents, so adjacent sequence numbers need not be.
    test "the next turn of a conversation reuses most of the last one's chunks" do
      before = body(10) |> CaptureBody.chunks() |> MapSet.new(&elem(&1, 0))
      next = CaptureBody.chunks(body(11))
      reused = Enum.count(next, fn {hash, _bytes} -> MapSet.member?(before, hash) end)

      assert reused > 0
      assert reused / length(next) > 0.5
    end

    test "an edit disturbs only the chunks around it" do
      body = body(9)
      chunks = CaptureBody.chunks(body)
      middle = div(byte_size(body), 2)
      <<head::binary-size(^middle), tail::binary>> = body
      # Changes one byte inside a string without touching any structure.
      [before_edit | after_edit] = :binary.split(tail, "\"text\":\"", [])
      edited = head <> before_edit <> "\"text\":\"Z" <> Enum.join(after_edit, "\"text\":\"")

      changed =
        CaptureBody.chunks(edited)
        |> Enum.reject(fn {hash, _bytes} -> List.keymember?(chunks, hash, 0) end)

      assert length(changed) <= 2
    end

    test "a body with no block boundary is one chunk" do
      assert [{_hash, "{\"prompt\":\"hi\"}"}] = CaptureBody.chunks(~s({"prompt":"hi"}))
    end

    test "plain Chat messages share history without type keys" do
      messages =
        for n <- 1..60,
            do: %{
              "role" => "user",
              "content" => "#{n}: " <> String.duplicate("conversation bytes ", 100)
            }

      first = Jason.encode!(%{"messages" => messages})

      second =
        Jason.encode!(%{"messages" => messages ++ [%{"role" => "assistant", "content" => "new"}]})

      chunks = CaptureBody.chunks(first)
      next = CaptureBody.chunks(second)
      reused = Enum.count(next, fn {hash, _} -> List.keymember?(chunks, hash, 0) end)
      assert reused / length(next) > 0.7
      assert IO.iodata_to_binary(Enum.map(next, &elem(&1, 1))) == second
    end

    test "even an unstructured or oversized piece respects the byte cap" do
      for body <- [:crypto.strong_rand_bytes(150_133), String.duplicate("é ⛰️", 20_000)] do
        chunks = CaptureBody.chunks(body)
        assert Enum.all?(chunks, fn {_hash, bytes} -> byte_size(bytes) <= 65_536 end)
        assert IO.iodata_to_binary(Enum.map(chunks, &elem(&1, 1))) == body
      end
    end
  end

  describe "put_chunks/2 and request_body/1" do
    test "a stored body reassembles, and a second body sends only its new chunks" do
      first = body(10)
      second = body(11)
      today = Date.utc_today()

      assert {:ok, first_written} = CaptureBody.put_chunks(CaptureBody.chunks(first), today)
      assert {:ok, second_written} = CaptureBody.put_chunks(CaptureBody.chunks(second), today)

      assert first_written == length(Enum.uniq_by(CaptureBody.chunks(first), &elem(&1, 0)))
      assert second_written < length(CaptureBody.chunks(second))

      assert CaptureBody.request_body(stored(first)) == first
      assert CaptureBody.request_body(stored(second)) == second
    end

    test "a missing chunk reads as no body, never as a different one" do
      body = body(3)
      chunks = CaptureBody.chunks(body)
      {:ok, _written} = CaptureBody.put_chunks(chunks, Date.utc_today())

      {gone, _bytes} = Enum.at(chunks, div(length(chunks), 2))
      Repo.delete_all(from c in "capture_chunks", where: c.hash == ^gone)

      ExUnit.CaptureLog.capture_log(fn ->
        assert CaptureBody.request_body(stored(body)) == nil
      end)
    end

    test "a row written before chunking reads as it was stored" do
      assert CaptureBody.request_body(%{request_body: "inline", request_chunks: nil}) == "inline"
      assert CaptureBody.request_body(%{request_body: nil, request_chunks: nil}) == nil
    end

    test "many rows reassemble from one read of their chunks" do
      bodies = [body(3), body(4), body(5)]
      for body <- bodies, do: CaptureBody.put_chunks(CaptureBody.chunks(body), Date.utc_today())

      assert bodies |> Enum.map(&stored/1) |> CaptureBody.request_bodies() == bodies
    end
  end

  describe "put_chunks/2 and the sweep" do
    test "a chunk referenced again today is dated today, whatever it was before" do
      [{hash, _bytes} | _rest] = chunks = CaptureBody.chunks(body(3))
      long_ago = Date.add(Date.utc_today(), -90)
      {:ok, _written} = CaptureBody.put_chunks(chunks, long_ago)

      {:ok, 0} = CaptureBody.put_chunks(chunks, Date.utc_today())

      assert Repo.one(
               from c in "capture_chunks",
                 where: c.hash == ^hash,
                 select: c.last_referenced_on
             ) == Date.utc_today()
    end
  end

  defp stored(body) do
    %{
      request_body: nil,
      request_chunks: body |> CaptureBody.chunks() |> Enum.map(&elem(&1, 0)),
      request_sha256: :crypto.hash(:sha256, body)
    }
  end
end
