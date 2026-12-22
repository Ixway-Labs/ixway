defmodule Ixway.Observe.DeriveClaimTest do
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.{Derive, DeriveClaim}
  alias Ixway.SessionFixture

  setup do
    {:ok, key, _secret} = Keys.create_key(%{name: "derive claim"})
    %{ids: SessionFixture.seed("cc-2.1.332-subagent-compaction", virtual_key_id: key.id)}
  end

  test "an active predecessor claim makes a child yield before rereading its input", %{ids: ids} do
    predecessor = ids[3]
    child = ids[4]
    event = [:ixway, :repo, :query]
    reader = self()
    hook = make_ref()

    :ok = :telemetry.attach(hook, event, &__MODULE__.sequence_read/4, reader)
    on_exit(fn -> :telemetry.detach(hook) end)

    assert DeriveClaim.run(predecessor, fn ->
             assert derive(child) == {:snooze, 1}
             refute findings?(predecessor)
             refute findings?(child)
             :held
           end) == :held

    child_uuid = Ecto.UUID.dump!(child)
    predecessor_uuid = Ecto.UUID.dump!(predecessor)
    assert_received {:input_read, ^child_uuid}
    refute_received {:input_read, ^predecessor_uuid}

    assert derive(child) == :ok
    assert_received {:input_read, ^predecessor_uuid}
    assert findings?(predecessor)
    assert findings?(child)
  end

  test "an expired claim can be taken and a previous owner cannot release its successor", %{
    ids: ids
  } do
    predecessor = ids[3]
    request = Ecto.UUID.dump!(predecessor)
    replacement = Ecto.UUID.bingenerate()

    Repo.query!(
      "INSERT INTO derive_claims VALUES ($1, $2, statement_timestamp() - interval '1 second')",
      [request, Ecto.UUID.bingenerate()]
    )

    assert DeriveClaim.run(predecessor, fn ->
             Repo.query!("UPDATE derive_claims SET owner = $2 WHERE request_id = $1", [
               request,
               replacement
             ])

             :taken
           end) == :taken

    assert Repo.query!("SELECT owner FROM derive_claims WHERE request_id = $1", [request]).rows ==
             [[replacement]]

    assert DeriveClaim.run(predecessor, fn -> flunk("live replacement ran twice") end) ==
             {:snooze, 1}
  end

  test "known-missing requests never begin work" do
    assert DeriveClaim.run(Ecto.UUID.generate(), fn -> flunk("missing request ran") end) == :ok
  end

  def sequence_read(_, _, %{source: "request_input_blocks", params: [id | _], query: query}, pid) do
    if pid == self() and String.contains?(query, ~s("content_blocks")),
      do: send(pid, {:input_read, id})
  end

  def sequence_read(_, _, _, _), do: :ok

  defp derive(request_id),
    do: Derive.perform(%Oban.Job{args: %{"request_id" => request_id, "source" => "settlement"}})

  defp findings?(id) do
    Repo.exists?(
      from r in "gateway_requests",
        where: r.id == type(^id, :binary_id) and not is_nil(r.cache_miss_class)
    )
  end
end
