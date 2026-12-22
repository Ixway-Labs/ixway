defmodule Ixway.Observe.DeriveBatchTest do
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.{Derive, DeriveBatch, DerivePressure, Envelope, Settlement}
  alias Ixway.SessionFixture

  test "orders ready turns within a bounded group and keeps scopes separate" do
    project = Ecto.UUID.bingenerate()
    key = Ecto.UUID.bingenerate()
    scope = %{project_id: project, virtual_key_id: key}
    early = row(1, scope)
    late = row(2, scope)
    generated = row(3, Map.put(scope, :session_source, "generated"))
    other_key = row(4, Map.put(scope, :virtual_key_id, Ecto.UUID.bingenerate()))
    other_project = row(5, Map.put(scope, :project_id, Ecto.UUID.bingenerate()))
    other_source = row(6, Map.put(scope, :session_source, "metadata"))
    shed = row(7, Map.put(scope, :request_body_shed, true))
    extra = row(8, scope)

    assert DeriveBatch.groups(
             Enum.map(
               [late, generated, other_key, other_project, early, other_source, shed, extra],
               &settled/1
             ),
             2
           ) == [
             [early.id, late.id],
             [generated.id],
             [other_key.id],
             [other_project.id],
             [other_source.id],
             [shed.id],
             [extra.id]
           ]
  end

  test "enqueues legacy-readable singles for unsupported rows and the enabled group once" do
    with_mode(4)
    scope = %{project_id: Ecto.UUID.bingenerate(), virtual_key_id: Ecto.UUID.bingenerate()}
    first = row(1, scope)
    second = row(2, scope)
    single = row(3, Map.put(scope, :in_thread, false))
    first_id = Ecto.UUID.load!(first.id)
    second_id = Ecto.UUID.load!(second.id)
    single_id = Ecto.UUID.load!(single.id)

    assert DeriveBatch.enqueue(Enum.map([second, single, first], &settled/1)) == :ok
    assert_enqueued(worker: DeriveBatch, args: %{"requests" => [first_id, second_id]})
    assert_enqueued(worker: Derive, args: %{"request_id" => single_id, "source" => "settlement"})
    assert length(all_enqueued(queue: :derive)) == 2
  end

  test "auto selects groups under sustained ready queue pressure and returns to singles" do
    with_mode(:auto)
    start_supervised!(DerivePressure)
    scope = %{project_id: Ecto.UUID.bingenerate(), virtual_key_id: Ecto.UUID.bingenerate()}
    rows = [settled(row(1, scope)), settled(row(2, scope))]

    assert DeriveBatch.enqueue(rows) == :ok
    assert length(all_enqueued(worker: Derive)) == 2

    # An unstaged retry does not represent ready queue pressure.
    from(j in Oban.Job, where: j.queue == "derive")
    |> Repo.update_all(
      set: [state: "scheduled", scheduled_at: DateTime.add(DateTime.utc_now(), -3)]
    )

    send(DerivePressure, :sample)
    send(DerivePressure, :sample)
    :sys.get_state(DerivePressure)
    refute DerivePressure.active?()

    from(j in Oban.Job, where: j.queue == "derive")
    |> Repo.update_all(set: [state: "available"])

    eventually(fn -> DerivePressure.active?() end)
    assert DeriveBatch.enqueue(rows) == :ok
    assert length(all_enqueued(worker: DeriveBatch)) == 1

    Repo.delete_all(Oban.Job)
    eventually(fn -> not DerivePressure.active?() end)
    assert DeriveBatch.enqueue(rows) == :ok
    assert length(all_enqueued(worker: Derive)) == 2
  end

  test "pressure requires two samples and expires independently of the sampler" do
    assert DerivePressure.transition({false, 0}, true) == {false, 1}
    assert DerivePressure.transition({false, 1}, false) == {false, 0}
    assert DerivePressure.transition({false, 1}, true) == {true, 0}
    assert DerivePressure.transition({true, 0}, false) == {true, 1}
    assert DerivePressure.transition({true, 1}, false) == {false, 0}
    assert DerivePressure.transition({true, 1}, :unavailable) == {false, 0}
    assert DerivePressure.fresh?(-1_000, -1_001)
    refute DerivePressure.fresh?(-1_000, -1_000)
    refute DerivePressure.fresh?(0, -1_001)
  end

  test "large or missing protected bodies take individual jobs" do
    scope = %{project_id: Ecto.UUID.bingenerate(), virtual_key_id: Ecto.UUID.bingenerate()}
    first = row(1, scope)
    oversized = row(2, scope)
    absent = row(3, scope)
    second = row(4, scope)

    assert DeriveBatch.groups(
             [
               settled(first, String.duplicate("x", 16_382), "{}"),
               settled(oversized, String.duplicate("x", 16_383), "{}"),
               settled(absent, nil, "{}"),
               settled(second)
             ],
             4
           ) == [[first.id, second.id], [oversized.id], [absent.id]]
  end

  test "a retried batch durably fans out once to independently retryable turns" do
    ids = [Ecto.UUID.generate(), Ecto.UUID.generate()]
    job = %Oban.Job{id: 123, attempt: 2, args: %{"requests" => ids}}

    assert DeriveBatch.perform(job) == :ok
    assert DeriveBatch.perform(%{job | attempt: 3}) == :ok

    assert all_enqueued(worker: Derive) |> Enum.map(& &1.args["request_id"]) |> Enum.sort() ==
             Enum.sort(ids)

    for id <- ids do
      assert_enqueued(
        worker: Derive,
        args: %{"request_id" => id, "source" => "settlement", "derive_batch_id" => 123}
      )
    end
  end

  test "normal work retains durable findings for every member" do
    {:ok, key, _secret} = Keys.create_key(%{name: "derive batch"})
    ids = SessionFixture.seed("cc-2.1.332-subagent-compaction", virtual_key_id: key.id)
    members = Enum.map([1, 2, 3, 4], &Map.fetch!(ids, &1))
    job = %Oban.Job{id: 123, attempt: 1, args: %{"requests" => members}}

    assert DeriveBatch.perform(job) == :ok
    stored = Enum.map(members, &Ecto.UUID.dump!/1)

    assert Repo.aggregate(
             from(r in "gateway_requests",
               where:
                 r.id in ^stored and r.derive_version == ^Derive.derive_version() and
                   not is_nil(r.cache_miss_class)
             ),
             :count
           ) == 4
  end

  defp with_mode(mode) do
    prior = Application.fetch_env(:ixway, DeriveBatch)
    Application.put_env(:ixway, DeriveBatch, mode)

    on_exit(fn ->
      case prior do
        {:ok, value} -> Application.put_env(:ixway, DeriveBatch, value)
        :error -> Application.delete_env(:ixway, DeriveBatch)
      end
    end)
  end

  defp eventually(fun, tries \\ 150)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, tries) do
    unless fun.() do
      Process.sleep(20)
      eventually(fun, tries - 1)
    end
  end

  defp settled(row, request \\ "{}", response \\ "{}") do
    envelope = %Envelope{
      ingress_dialect: :openai_chat,
      method: "POST",
      path: "/v1/chat/completions",
      requested_at: row.requested_at,
      status: :ok,
      request_body: request,
      response_body: response
    }

    {%Settlement{envelope: envelope, usage: nil, costing: nil, fields: %{}}, row}
  end

  defp row(offset, overrides) do
    Map.merge(
      %{
        id: Ecto.UUID.bingenerate(),
        requested_at: DateTime.add(~U[2026-01-01 00:00:00Z], offset),
        session_id: "session",
        session_source: "client_header",
        in_thread: true,
        interrupted: false,
        request_body_shed: false
      },
      overrides
    )
  end
end
