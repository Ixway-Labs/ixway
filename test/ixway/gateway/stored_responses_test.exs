defmodule Ixway.Gateway.StoredResponsesTest do
  use ExUnit.Case, async: false

  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Backend, StoredResponses}

  @ours <<1::128>>
  @theirs <<2::128>>
  @now ~U[2030-01-15 12:00:00.000000Z]

  setup do
    StoredResponses.reset()
    original = Application.get_env(:ixway, StoredResponses)

    on_exit(fn ->
      StoredResponses.reset()
      Application.put_env(:ixway, StoredResponses, original)
    end)
  end

  defp limits(opts), do: Application.put_env(:ixway, StoredResponses, opts)
  defp item(id), do: {:item, id}
  defp ago(seconds), do: DateTime.add(@now, -seconds, :second)

  # The owner handles its mailbox in order, so a call returns after the trim.
  defp settle, do: :sys.get_state(StoredResponses)

  test "names the first reference another project created, and only that" do
    :ok = StoredResponses.put(["resp_a", "msg_a"], @ours, @now)
    :ok = StoredResponses.put(["resp_b"], @theirs, @now)

    assert StoredResponses.foreign([item("msg_a"), item("unknown")], @ours) == nil
    assert StoredResponses.foreign([], @ours) == nil

    assert StoredResponses.foreign([item("msg_a"), {:previous_response_id, "resp_b"}], @ours) ==
             {:previous_response_id, "resp_b"}
  end

  test "the earlier request keeps an id two projects report, in either order" do
    StoredResponses.put(["first"], @ours, ago(10))
    StoredResponses.put(["first"], @theirs, ago(5))
    StoredResponses.put(["second"], @theirs, ago(5))
    StoredResponses.put(["second"], @ours, ago(10))

    for id <- ["first", "second"] do
      assert StoredResponses.foreign([item(id)], @ours) == nil
      assert StoredResponses.foreign([item(id)], @theirs) == item(id)
    end
  end

  test "ids that are absent, empty or longer than the ledger keeps are not recorded" do
    StoredResponses.put([nil, "", String.duplicate("x", 256), 7], @ours, @now)
    assert StoredResponses.size() == 0
  end

  test "past the bound the oldest ids go, and one trim leaves room" do
    limits(max_ids: 100, window_days: 30)
    for n <- 1..101, do: StoredResponses.put(["id-#{n}"], @ours, ago(1_000 - n))
    settle()

    assert StoredResponses.size() == 90
    assert StoredResponses.foreign([item("id-101")], @theirs)
    refute StoredResponses.foreign([item("id-1")], @theirs)
  end

  test "the sweep forgets ids older than the window" do
    limits(max_ids: 100, window_days: 2)
    today = DateTime.utc_now()
    StoredResponses.put(["old"], @ours, DateTime.add(today, -3, :day))
    StoredResponses.put(["recent"], @ours, DateTime.add(today, -1, :day))

    send(StoredResponses, :sweep)
    settle()

    refute StoredResponses.foreign([item("old")], @theirs)
    assert StoredResponses.foreign([item("recent")], @theirs)
  end

  test "a recorded id does not keep the reply it was cut from in memory" do
    reply = String.duplicate("x", 100_000) <> "resp_cut_from_a_reply"
    id = binary_part(reply, 100_000, 21)
    StoredResponses.put([id], @ours, @now)

    [{stored, _owner, _at}] = :ets.lookup(:ixway_gateway_stored_responses, id)
    assert :binary.referenced_byte_size(stored) < 1_000
  end

  test "a key without a project owns as the default project, like its ledger rows" do
    assert StoredResponses.owner(%{project_id: nil}) == Ecto.UUID.dump!(Project.default_id())

    id = Ecto.UUID.generate()
    assert StoredResponses.owner(%{project_id: id}) == Ecto.UUID.dump!(id)
  end

  describe "records?/1" do
    test "is true for a credential Ixway holds, one or several" do
      assert StoredResponses.records?(%Backend{
               id: "a",
               dialect: :responses,
               auth: {:bearer, "k"}
             })

      assert StoredResponses.records?(%Backend{id: "a", provider: :openai, auth: :provider})

      assert StoredResponses.records?(%Backend{
               id: "a",
               dialect: :responses,
               credentials: [%{id: "one"}]
             })
    end

    test "is false for the caller's own credential, for none, and for Codex" do
      for backend <- [
            %Backend{id: "a", dialect: :responses, auth: :client_passthrough},
            %Backend{id: "a", dialect: :responses, auth: :none},
            %Backend{id: "a", provider: :openai_codex, codex_account_id: "account"},
            %Backend{
              id: "a",
              dialect: :responses,
              auth: {:bearer, "k"},
              base_url: "https://chatgpt.com/backend-api"
            }
          ],
          do: refute(StoredResponses.records?(backend))
    end
  end

  test "while its owner is down, nothing is refused and nothing raises" do
    StoredResponses.put(["resp"], @ours, @now)
    :ok = Supervisor.terminate_child(Ixway.Supervisor, StoredResponses)

    try do
      assert StoredResponses.foreign([item("resp")], @theirs) == nil
      assert StoredResponses.put(["resp"], @ours, @now) == :ok
      assert StoredResponses.reset() == :ok
    after
      {:ok, _pid} = Supervisor.restart_child(Ixway.Supervisor, StoredResponses)
    end
  end
end
