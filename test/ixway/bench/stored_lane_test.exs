defmodule Ixway.Bench.StoredLaneTest do
  @moduledoc """
  The `stored_*` lane only prices the ownership check if its request reaches
  it: every id is looked up and known, none is refused, and each reply is one
  new record.
  """

  use ExUnit.Case, async: false

  alias Ixway.Bench.{StoredLane, StubProvider}
  alias Ixway.Dialect.Responses
  alias Ixway.Gateway.{Backend, Key, StoredResponses}
  alias IxwayWeb.Plugs.Gateway.StoredOwnership

  setup do
    on_exit(&StoredResponses.reset/0)
    %{key: %Key{id: Ecto.UUID.generate()}}
  end

  test "every id the request names is known, and belongs to the bench key", %{key: key} do
    StoredLane.arm(key)
    references = StoredLane.body() |> Jason.decode!() |> Responses.stored_references()

    assert %{references: 51, recorded: 0} = StoredLane.evidence()
    assert length(references) == 51
    refute StoredResponses.foreign(references, StoredResponses.owner(key))

    for reference <- references,
        do: assert(StoredResponses.foreign([reference], <<9::128>>) == reference)
  end

  test "each reply is recorded once, from the bytes the stub streams", %{key: key} do
    StoredLane.arm(key)
    assert StoredResponses.records?(struct!(Backend, StoredLane.backend("http://stub")))

    for n <- 1..2 do
      body = IO.iodata_to_binary(StoredLane.chunks())
      assert [_, id] = Regex.run(~r/"id":"(resp_bench_\d+)"/, body)
      assert StoredOwnership.reply_id(true, body) == id
      StoredResponses.put([id], StoredResponses.owner(key), DateTime.utc_now())
      assert StoredLane.evidence().recorded == n
    end
  end

  test "a reply has as many chunks as the passthrough stream it is compared with" do
    assert length(StoredLane.chunks()) == length(StubProvider.bench_stream_chunks())
  end
end
