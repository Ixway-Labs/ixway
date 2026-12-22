defmodule Ixway.MyUsageTest do
  use Ixway.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ixway.{Access, MyUsage}
  alias Ixway.MyUsageFixtures, as: Fixtures
  alias Ixway.Observe.RequestRecord

  setup do
    project = Fixtures.project()
    alice = Fixtures.person(project, model: "alice-model", cost: "0.50")
    bob = Fixtures.person(project, model: "bob-model", cost: "2.00")
    owner = Fixtures.person(project, role: "owner", model: "owner-model", cost: "1.00")
    shared = Fixtures.shared(project)

    scopes =
      for {name, p} <- [alice: alice, bob: bob, owner: owner], into: %{} do
        {name, Access.scope(Ixway.Repo.get!(Ixway.Accounts.User, p.fixture.key.owner_user_id))}
      end

    %{people: %{alice: alice, bob: bob, owner: owner, shared: shared}, scopes: scopes}
  end

  defp bounds, do: MyUsage.bounds(:week)

  test "requests are the viewer's personal keys only; an owner reads only their own",
       %{people: p, scopes: s} do
    ids = fn caller ->
      Ixway.Repo.all(Ecto.Query.select(MyUsage.requests(caller), [request: r], r.id))
      |> Enum.map(&Ecto.UUID.cast!/1)
      |> Enum.sort()
    end

    assert ids.(s.alice) == Enum.sort(p.alice.ids)
    assert ids.(s.bob) == Enum.sort(p.bob.ids)
    assert ids.(s.owner) == Enum.sort(p.owner.ids)
    assert ids.(nil) == []
  end

  test "stats count only my requests, spend and outputs", %{scopes: s} do
    %{from: from, to: to} = bounds()

    assert %{requests: 4, outputs: 1} = alice = MyUsage.stats(s.alice, from, to)
    assert Decimal.equal?(alice.spend, Decimal.new("2.00"))
    assert %{requests: 4, outputs: 1} = owner = MyUsage.stats(s.owner, from, to)
    assert Decimal.equal?(owner.spend, Decimal.new("4.00"))
  end

  test "the previous period excludes the current one", %{scopes: s} do
    %{from: from, prev_from: prev_from} = bounds()
    assert MyUsage.stats(s.alice, prev_from, from).requests == 0
  end

  test "spend by model and sessions hold only my data", %{people: p, scopes: s} do
    %{from: from, to: to} = bounds()

    assert [%{model: "alice-model", requests: 4}] = MyUsage.spend_by_model(s.alice, from, to)
    assert [%{model: "owner-model"}] = MyUsage.spend_by_model(s.owner, from, to)

    assert [%{id: id, requests: 4}] = MyUsage.sessions(s.alice, from, to)
    assert id == p.alice.session_id
    assert [%{id: owner_session}] = MyUsage.sessions(s.owner, from, to)
    assert owner_session == p.owner.session_id
  end

  test "spend by model states tokens, input plus output; no recorded usage is unknown, never 0",
       %{people: p, scopes: s} do
    %{from: from, to: to} = bounds()

    set_usage = fn ids, usage ->
      Ixway.Repo.update_all(from(r in RequestRecord, where: r.id in ^ids), set: [usage: usage])
    end

    # The replay requests recorded no usage.
    assert [%{model: "alice-model", tokens: nil}] = MyUsage.spend_by_model(s.alice, from, to)

    # Four requests of 100 in and 10 out: 440. Bob's are not Alice's.
    set_usage.(p.alice.ids, %{"input_tokens" => 100, "output_tokens" => 10})
    set_usage.(p.bob.ids, %{"input_tokens" => 1, "output_tokens" => 1})
    assert [%{tokens: 440}] = MyUsage.spend_by_model(s.alice, from, to)
    assert [%{tokens: 8}] = MyUsage.spend_by_model(s.bob, from, to)

    # One request that recorded usage is enough to state the figure.
    set_usage.(tl(p.alice.ids), nil)
    assert [%{tokens: 110}] = MyUsage.spend_by_model(s.alice, from, to)

    # Input is total input: Anthropic's raw meter (12) excludes the 50,000
    # read from and 2,500 written to the cache; all of it is Input.
    set_usage.([hd(p.alice.ids)], %{
      "input_tokens" => 12,
      "output_tokens" => 40,
      "cache_read_tokens" => 50_000,
      "cache_write_tokens" => 2_500,
      "input_includes_cached" => false
    })

    assert [%{tokens: 52_552}] = MyUsage.spend_by_model(s.alice, from, to)
  end

  test "token totals are my Input, cache read and output; unreported is unknown, never 0",
       %{people: p, scopes: s} do
    %{from: from, to: to} = bounds()

    set_usage = fn ids, usage ->
      Ixway.Repo.update_all(from(r in RequestRecord, where: r.id in ^ids), set: [usage: usage])
    end

    # Nothing on my keys reported usage: every side is unknown.
    assert MyUsage.token_totals(s.alice, from, to) ==
             %{total_input_tokens: nil, cache_read_tokens: nil, output_tokens: nil}

    # One Anthropic-style request: raw 12 excludes 50,000 read and 2,500
    # written, so Input is 52,512. One OpenAI-style request: raw 1,000
    # includes its 600 cache read, so Input is 1,000.
    [first, second | _] = p.alice.ids

    set_usage.([first], %{
      "input_tokens" => 12,
      "output_tokens" => 40,
      "cache_read_tokens" => 50_000,
      "cache_write_tokens" => 2_500,
      "input_includes_cached" => false
    })

    set_usage.([second], %{
      "input_tokens" => 1_000,
      "output_tokens" => 60,
      "cache_read_tokens" => 600,
      "input_includes_cached" => true
    })

    # Everyone else's tokens, the shared key's and the owner's included,
    # are not mine, and the owner's are not Alice's.
    set_usage.(p.bob.ids ++ p.owner.ids ++ p.shared.ids, %{
      "input_tokens" => 7_777,
      "output_tokens" => 7_777,
      "cache_read_tokens" => 7_777
    })

    assert MyUsage.token_totals(s.alice, from, to) ==
             %{total_input_tokens: 53_512, cache_read_tokens: 50_600, output_tokens: 100}

    assert MyUsage.token_totals(s.bob, from, to) ==
             %{
               total_input_tokens: 4 * 15_554,
               cache_read_tokens: 4 * 7_777,
               output_tokens: 4 * 7_777
             }

    # An owner reads their own custody only, never the deployment's.
    assert MyUsage.token_totals(s.owner, from, to).output_tokens == 4 * 7_777
    assert MyUsage.token_totals(nil, from, to).output_tokens == nil
  end

  test "a session is wholly mine only when no other key sent a request in it", %{
    people: p,
    scopes: s
  } do
    alice_keys = MyUsage.key_ids(s.alice)
    sessions = [p.alice.session_id, p.bob.session_id]

    assert MyUsage.wholly_mine(alice_keys, sessions) == MapSet.new([p.alice.session_id])
    assert MyUsage.wholly_mine([], sessions) == MapSet.new()
    assert MyUsage.wholly_mine(alice_keys, []) == MapSet.new()

    [one | _] = p.alice.ids
    other_key = hd(MyUsage.key_ids(s.bob))

    Ixway.Repo.update_all(from(r in RequestRecord, where: r.id == ^one),
      set: [virtual_key_id: other_key]
    )

    assert MyUsage.wholly_mine(alice_keys, [p.alice.session_id]) == MapSet.new()
  end

  test "the model picker lists only models served on my keys", %{scopes: s} do
    since = DateTime.add(DateTime.utc_now(), -7, :day)

    assert MyUsage.models(MyUsage.key_ids(s.alice), since) == ["alice-model"]
    assert MyUsage.models([], since) == []
  end

  test "outputs are mine, by kind and one row each", %{people: p, scopes: s} do
    %{from: from, to: to} = bounds()

    alice = MyUsage.outputs_report(s.alice, from, to)
    assert alice.by_kind == [%{kind: "commit", count: 1}]
    assert [%{session_id: id, kind: "commit", roles: []}] = alice.rows
    assert id == p.alice.session_id

    assert [%{session_id: owner_session}] = MyUsage.outputs_report(s.owner, from, to).rows
    assert owner_session == p.owner.session_id

    assert MyUsage.outputs_report(s.alice, from, to, kind: "file").rows == []
    assert [_] = MyUsage.outputs_report(s.alice, from, to, repository: :none).rows
  end

  test "an output's locator and repository need the reader's own content", %{scopes: s} do
    %{from: from, to: to} = bounds()

    refute MyUsage.outputs_report(s.alice, from, to).content?
    assert [%{locator: nil}] = MyUsage.outputs_report(s.alice, from, to).rows

    owner = MyUsage.outputs_report(s.owner, from, to)
    assert owner.content?
    assert [%{locator: locator}] = owner.rows
    assert is_binary(locator)
  end

  test "a revoked project grant empties the viewer's reads", %{people: p, scopes: s} do
    %{from: from, to: to} = bounds()

    Ixway.Repo.delete_all(
      Ecto.Query.from(g in Ixway.Accounts.AccessGrant,
        where: g.user_id == ^p.alice.fixture.key.owner_user_id
      )
    )

    assert MyUsage.stats(s.alice, from, to).requests == 0
  end

  test "windows parse to a seven-day default" do
    assert MyUsage.parse_window(nil) == :week
    assert MyUsage.parse_window("month") == :month
    assert MyUsage.parse_window("forever") == :week
  end
end
