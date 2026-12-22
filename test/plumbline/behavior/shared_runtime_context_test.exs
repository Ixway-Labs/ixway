defmodule Ixway.SharedRuntime.ContextTest do
  use ExUnit.Case, async: true
  alias Ixway.SharedRuntime.{Context, TestAdapter}

  @moduletag obligation: "tenant.authority"

  @tag scenario: "verified"
  test "only a verified destination and purpose can establish a bounded scope" do
    a = TestAdapter.issue()
    evidence = {:verified_transport, a}
    assert {:ok, ^a} = Context.resolve(TestAdapter, evidence, :fixture)

    assert {:error, :unsupported_adapter} = Context.resolve(nil, evidence, :fixture)
    assert {:error, :unauthenticated} = Context.resolve(TestAdapter, a.audience, :fixture)
    assert {:error, :unauthenticated} = Context.resolve(TestAdapter, evidence, :other)

    for changes <- [
          %{tenant_id: Ecto.UUID.generate()},
          %{boot_id: Ecto.UUID.generate()},
          %{cell_id: Ecto.UUID.generate()},
          %{assignment_id: Ecto.UUID.generate()},
          %{actor: {:system, "another-actor", 1}},
          %{storage_era: 2},
          %{authority_epoch: 2},
          %{placement_generation: 2},
          %{audience: "https://sibling.example.test"}
        ] do
      assert {:error, :unauthenticated} = Context.validate(TestAdapter, struct!(a, changes))
    end

    for expiry <- [-1, 120] do
      expired_or_unbounded =
        TestAdapter.issue(%{expires_at: System.system_time(:second) + expiry})

      assert {:error, :unauthenticated} = Context.validate(TestAdapter, expired_or_unbounded)
    end
  end

  @tag scenario: "nested"
  test "nesting and process reuse recover the original scope on every exit path" do
    a = TestAdapter.issue()
    b = TestAdapter.issue()

    assert {:error, :unauthenticated} = Context.current()

    assert {:ok, :settled} =
             Context.within(TestAdapter, a, fn ->
               assert {:ok, ^a} = Context.current()

               assert {:error, :context_conflict} =
                        Context.within(TestAdapter, b, fn -> flunk("sibling scope entered") end)

               assert {:ok, {:ok, ^a}} = Context.within(TestAdapter, a, &Context.current/0)

               refute inspect(a) =~ "proof:"
               :settled
             end)

    assert {:error, :unauthenticated} = Context.current()

    assert_raise ArgumentError, fn ->
      Context.within(TestAdapter, a, fn -> raise ArgumentError end)
    end

    assert {:error, :unauthenticated} = Context.current()
    assert catch_throw(Context.within(TestAdapter, a, fn -> throw(:aborted) end)) == :aborted
    assert {:error, :unauthenticated} = Context.current()
    assert catch_exit(Context.within(TestAdapter, a, fn -> exit(:cancelled) end)) == :cancelled
    assert {:error, :unauthenticated} = Context.current()
    assert {:ok, {:ok, ^b}} = Context.within(TestAdapter, b, &Context.current/0)
  end

  @tag scenario: "task"
  test "a task receives no ambient context and can enter an explicitly passed binding" do
    a = TestAdapter.issue()

    assert {:ok, {:ok, {:ok, ^a}}} =
             Context.within(TestAdapter, a, fn ->
               Task.async(fn ->
                 assert {:error, :unauthenticated} = Context.current()
                 Context.within(TestAdapter, a, &Context.current/0)
               end)
               |> Task.await()
             end)
  end

  @tag scenario: "revisions"
  test "valid signatures cannot authorize invalid assignment or actor revisions" do
    for {field, minimum} <- [storage_era: 1, placement_generation: 1, authority_epoch: 0] do
      assert :ok = Context.validate(TestAdapter, TestAdapter.issue(%{field => minimum}))

      for invalid <- [minimum - 1, "1", 1.0] do
        binding = TestAdapter.issue(%{field => invalid})
        assert {:error, :unauthenticated} = Context.validate(TestAdapter, binding)
      end
    end

    assert :ok = Context.validate(TestAdapter, TestAdapter.issue(%{actor: {:system, "a", 0}}))

    for actor <- [{nil, "a", 1}, {"system", "a", 1}, {:system, "", 1}, {:system, nil, 1}] do
      assert {:error, :unauthenticated} =
               Context.validate(TestAdapter, TestAdapter.issue(%{actor: actor}))
    end

    for revision <- [-1, "1", 1.0] do
      binding = TestAdapter.issue(%{actor: {:system, "a", revision}})
      assert {:error, :unauthenticated} = Context.validate(TestAdapter, binding)
    end
  end
end
