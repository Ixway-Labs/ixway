defmodule Ixway.ManagementTest do
  use Ixway.DataCase, async: false
  alias Ixway.{Installation, Management}
  alias Ixway.Management.{Assertion, Canonical, Contract}
  import Ixway.ManagementFixtures

  test "trust binding is one-use, payload-bound and recoverable after a lost response" do
    f = managed_fixture()
    assert {:error, :unauthenticated} = Management.bind(String.duplicate("x", 43), f.payload)
    assert {:ok, receipt} = Management.bind(f.bootstrap, f.payload)
    valid_contract!("bootstrap_request", f.payload)
    valid_contract!("bootstrap_result", receipt)
    assert receipt["authority_epoch"] == 1
    assert {:ok, ^receipt} = Management.bind(f.bootstrap, f.payload)
    changed = put_in(f.payload, ["trust", "subject"], "other")
    assert {:error, :idempotency_conflict} = Management.bind(f.bootstrap, changed)

    assert {:error, :bootstrap_consumed} =
             Management.bind(f.bootstrap, %{f.payload | "operation_id" => Ecto.UUID.generate()})

    assert {:ok, %{"receipts" => [%{"result" => ^receipt, "epoch" => 0}]}} =
             Management.operation(assertion(f), f.payload["operation_id"])

    assert Repo.query!("SELECT count(*) FROM management_receipts").rows == [[1]]
    assert Installation.current().bootstrap_hash != f.bootstrap
  end

  test "expired bootstrap and a private or symmetric verification key are refused" do
    f = managed_fixture()

    Repo.query!(
      "UPDATE installation_identity SET bootstrap_expires_at=timezone('utc',now())-interval '1 second'"
    )

    assert {:error, :unauthenticated} = Management.bind(f.bootstrap, f.payload)
    {_, private} = JOSE.JWK.to_map(f.key)

    assert {:error, :invalid_trust} =
             Assertion.validate_trust(%{f.trust | "keys" => [Map.put(private, "kid", "key-1")]})

    assert {:error, :invalid_trust} =
             Assertion.validate_trust(%{f.trust | "keys" => [%{"kty" => "oct", "k" => "secret"}]})

    assert {:error, :invalid_trust} =
             Assertion.validate_trust(%{f.trust | "scopes" => ["admin:all"]})

    assert {:error, :invalid_trust} =
             Assertion.validate_trust(%{f.trust | "keys" => f.trust["keys"] ++ f.trust["keys"]})
  end

  test "capabilities describe only implemented contracts and no secrets" do
    f = bound_fixture()
    assert {:ok, result} = Management.discover(assertion(f))
    valid_contract!("capabilities", result)
    assert result["installation_id"] == f.id
    assert result["schema_revision"] >= 20_261_018_213_029

    assert result["capabilities"] == %{
             "installation_identity" => 1,
             "management_trust" => 2,
             "operation_receipts" => 1,
             "external_identity" => 1,
             "federated_session_policy" => 1,
             "managed_authority" => 1,
             "authority_manifests" => 1,
             "managed_policy" => 1,
             "managed_ownership" => 1,
             "usage_receipts" => 1,
             "usage_policy" => 1,
             "usage_dispatch_custody" => 1,
             "runtime_lifecycle" => 1,
             "runtime_metrics" => 1,
             "scoped_runtime_metrics" => 2,
             "observation_durability" => 1,
             "storage_restore_fence" => 1
           }

    refute Jason.encode!(result) =~ f.bootstrap
    refute Map.has_key?(result, "trust")
  end

  test "wrong installation, epoch, generation, issuer, subject, scope, time or key fails closed" do
    f = bound_fixture()
    now = System.system_time(:second)

    for change <- [
          %{"aud" => "urn:ixway:installation:" <> Ecto.UUID.generate()},
          %{"aud" => ["urn:ixway:installation:" <> f.id]},
          %{"epoch" => 0},
          %{"epoch" => 1.0},
          %{"generation" => 2},
          %{"iss" => "urn:other"},
          %{"sub" => "another-directory"},
          %{"scope" => ["directory:write"]},
          %{"scope" => ["capabilities:read", "admin:all"]},
          %{"exp" => now},
          # Bind both timestamps: crossing a second while signing must not turn
          # this deliberately excessive 61-second lifetime into an allowed 60.
          %{"iat" => now, "nbf" => now, "exp" => now + 61},
          %{"nbf" => now + 20},
          %{"iat" => now + 20},
          %{"jti" => nil},
          %{"nbf" => nil}
        ] do
      assert {:error, :unauthenticated} = Management.discover(assertion(f, change)),
             inspect(change)
    end

    assert {:error, :unauthenticated} =
             Management.discover(assertion(f, %{}, key: JOSE.JWK.generate_key({:ec, :secp256r1})))

    assert {:error, :unauthenticated} = Management.discover(assertion(f, %{}, typ: "JWT"))

    assert {:error, :unauthenticated} =
             Management.discover(
               assertion(f, %{}, alg: "HS256", key: JOSE.JWK.generate_key({:oct, 32}))
             )

    for malformed <- [nil, "invalid", "a.b.c", String.duplicate("a", 8193)] do
      assert {:error, :unauthenticated} = Management.discover(malformed)
    end
  end

  test "epoch change immediately invalidates an otherwise valid assertion" do
    f = bound_fixture()
    token = assertion(f)
    assert {:ok, _} = Management.discover(token)
    Repo.query!("UPDATE installation_identity SET authority_epoch=authority_epoch+1")
    assert {:error, :unauthenticated} = Management.discover(token)
    assert {:ok, _} = Management.discover(assertion(f, %{"epoch" => 2}))

    assert {:ok, historical} =
             Management.operation(assertion(f, %{"epoch" => 2}), f.payload["operation_id"])

    valid_contract!("operation_result", historical)
  end

  test "mutation receipts bind exact payload, authorize each retry and roll back failed effects" do
    f = bound_fixture()
    payload = %{"operation_id" => Ecto.UUID.generate(), "revision" => 1}
    token = command_token(f, payload)

    apply_effect = fn _, _ ->
      send(self(), :applied)
      {:ok, %{"status" => "committed"}}
    end

    assert {:ok, result} =
             Management.command(token, "directory:write", "test.effect", payload, apply_effect)

    assert_received :applied

    assert {:ok, ^result} =
             Management.command(token, "directory:write", "test.effect", payload, apply_effect)

    refute_received :applied
    changed = %{payload | "revision" => 2}

    assert {:error, :unauthenticated} =
             Management.command(token, "directory:write", "test.effect", changed, apply_effect)

    assert {:error, :idempotency_conflict} =
             Management.command(
               command_token(f, changed),
               "directory:write",
               "test.effect",
               changed,
               apply_effect
             )

    fresh = %{payload | "operation_id" => Ecto.UUID.generate()}

    assert {:error, :declined} =
             Management.command(
               command_token(f, fresh),
               "directory:write",
               "test.effect",
               fresh,
               fn _, _ ->
                 Repo.query!("UPDATE installation_identity SET placement_generation=2")
                 {:error, :declined}
               end
             )

    assert Installation.current().placement_generation == 1
    assert {:error, :not_found} = Management.operation(assertion(f), fresh["operation_id"])
  end

  test "canonical encoding agrees across object order and refuses ambiguous numeric types" do
    assert Canonical.encode(%{"z" => [true, nil], "a" => %{"b" => 1}}) ==
             ~s({"a":{"b":1},"z":[true,null]})

    assert Canonical.digest(%{"b" => 2, "a" => 1}) == :crypto.hash(:sha256, ~s({"a":1,"b":2}))
    assert_raise ArgumentError, fn -> Canonical.encode(%{"a" => 1.0}) end
    assert_raise ArgumentError, fn -> Canonical.encode(%{a: 1}) end
  end

  defp command_token(f, payload) do
    assertion(f, %{
      "jti" => payload["operation_id"],
      "operation" => "test.effect",
      "scope" => ["directory:write"],
      "request_sha256" => Base.encode16(Canonical.digest(payload), case: :lower)
    })
  end

  defp valid_contract!(name, value) do
    root = Contract.schema(name) |> JSV.build!()
    assert {:ok, _} = JSV.validate(value, root)
  end

  describe "pre-lock rejection" do
    test "junk, forged and unscoped tokens never reach the transaction or advisory lock" do
      f = bound_fixture()
      payload = %{"operation_id" => Ecto.UUID.generate(), "revision" => 1}
      effect = fn _, _ -> flunk("effect must not run") end

      wrong_scope = command_token(f, payload)

      queries =
        recorded_queries(fn ->
          for token <- ["junk", String.duplicate("a", 9000), nil, "a.b.c", wrong_scope] do
            assert {:error, :unauthenticated} =
                     Management.command(token, "usage:write", "test.effect", payload, effect)
          end

          assert {:error, :unauthenticated} = Management.Usage.pending("junk")

          assert {:error, :unauthenticated} =
                   Management.bind(String.duplicate("x", 43), bind_payload(f))
        end)

      refute Enum.any?(queries, &(&1 =~ "advisory"))
      refute Enum.any?(queries, &(&1 =~ "management_receipts"))
    end

    test "a valid token still serializes under the lock and replay stays receipt-bound" do
      f = bound_fixture()
      payload = %{"operation_id" => Ecto.UUID.generate(), "revision" => 1}
      token = command_token(f, payload)
      effect = fn _, _ -> {:ok, %{"status" => "committed"}} end

      queries =
        recorded_queries(fn ->
          assert {:ok, _} =
                   Management.command(token, "directory:write", "test.effect", payload, effect)
        end)

      assert Enum.any?(queries, &(&1 =~ "advisory"))
    end

    test "standalone installs answer without any database work" do
      previous = Application.get_env(:ixway, Installation)
      Application.put_env(:ixway, Installation, mode: :standalone)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:ixway, Installation, previous),
          else: Application.delete_env(:ixway, Installation)
      end)

      queries =
        recorded_queries(fn ->
          assert {:error, :unauthenticated} =
                   Management.command(
                     "junk",
                     "usage:write",
                     "k",
                     %{"operation_id" => Ecto.UUID.generate()},
                     fn _, _ -> {:ok, %{}} end
                   )

          assert {:error, :disabled} = Management.Usage.pending("junk")
          assert {:error, :disabled} = Management.preflight("junk", "usage:read")
          assert {:error, :disabled} = Management.discover("junk")
        end)

      assert queries == []
    end
  end

  defp bind_payload(f), do: f.payload

  defp recorded_queries(fun) do
    handler = {__MODULE__, make_ref()}
    owner = self()

    :ok =
      :telemetry.attach(
        handler,
        [:ixway, :repo, :query],
        fn _e, _m, meta, _ -> if self() == owner, do: send(owner, {:q, handler, meta.query}) end,
        nil
      )

    try do
      fun.()
      drain(handler, [])
    after
      :telemetry.detach(handler)
    end
  end

  defp drain(handler, acc) do
    receive do
      {:q, ^handler, q} -> drain(handler, [q | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
