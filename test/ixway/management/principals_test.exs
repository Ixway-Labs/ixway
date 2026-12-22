defmodule Ixway.Management.PrincipalsTest do
  use Ixway.DataCase, async: false
  import Ixway.ManagementFixtures
  alias Ixway.{Installation, Management}
  alias Ixway.Management.{Assertion, Canonical, Contract, Trust}

  test "explicit v2 trust gives runtime, directory and usage separate authority" do
    f = v2_fixture()

    for {principal, allowed, refused} <- [
          {f.runtime, "runtime:read", ~w(directory:write authority:write usage:write)},
          {f.directory, "directory:write", ~w(runtime:write usage:write)},
          {f.usage, "usage:write", ~w(runtime:write directory:write authority:write)}
        ] do
      assert {:ok, _} = verify(principal, allowed)

      for scope <- refused do
        assert {:error, :unauthenticated} = verify(principal, scope)
        payload = %{"operation_id" => Ecto.UUID.generate()}

        assert {:error, :unauthenticated} =
                 Management.command(
                   command_token(principal, payload, scope),
                   scope,
                   "test.effect",
                   payload,
                   fn _, _ -> flunk("another principal reached the mutation") end
                 )
      end
    end

    assert {:ok, _} = JSV.validate(f.trust, Contract.schema("trust_v2") |> JSV.build!())
    assert {:ok, capabilities} = Management.discover(assertion(f.runtime))
    assert capabilities["capabilities"]["management_trust"] == 2
  end

  test "another issuer, subject or key never borrows a principal's scopes" do
    f = v2_fixture()

    for changes <- [
          %{"iss" => f.directory.trust["issuer"]},
          %{"sub" => f.directory.trust["subject"]},
          %{
            "iss" => f.directory.trust["issuer"],
            "sub" => f.directory.trust["subject"]
          },
          %{"scope" => ["runtime:read", "directory:write"]},
          %{"epoch" => 2},
          %{"generation" => 2}
        ] do
      token = assertion(f.runtime, Map.merge(%{"scope" => ["directory:write"]}, changes))

      assert {:error, :unauthenticated} =
               Assertion.verify(token, Installation.current(), "directory:write")
    end

    assert {:error, :unauthenticated} =
             Assertion.verify(
               assertion(f.directory, %{"scope" => ["directory:write"]}, key: f.runtime.key),
               Installation.current(),
               "directory:write"
             )
  end

  test "trust refuses shared key material, duplicate identities, nesting and private keys" do
    f = v2_fixture()
    p = f.runtime.trust
    {_, private} = JOSE.JWK.to_map(f.runtime.key)
    [public] = p["keys"]
    alphabet = ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    x = public["x"]
    last = Enum.find_index(alphabet, &(&1 == :binary.last(x)))
    alternate_x = binary_part(x, 0, 42) <> <<Enum.at(alphabet, last + 1)>>
    assert Base.url_decode64(x, padding: false) == Base.url_decode64(alternate_x, padding: false)
    alternate_key = public |> Map.put("kid", "alias") |> Map.put("x", alternate_x)

    for principals <- [
          [p, %{p | "subject" => "another"}],
          [p, %{p | "subject" => "encoded-alias", "keys" => [alternate_key]}],
          [p, %{p | "keys" => f.directory.trust["keys"]}],
          [%{p | "keys" => [Map.put(private, "kid", "key-1")]}],
          [f.trust],
          List.duplicate(p, 9),
          []
        ] do
      assert {:error, :invalid_trust} =
               Assertion.validate_trust(%{"version" => 2, "principals" => principals})
    end

    assert {:error, :invalid_trust} = Assertion.validate_trust(Map.put(f.trust, "extra", true))
  end

  test "receipt custody distinguishes identical subjects from different issuers" do
    first = managed_fixture()
    second = principal(first, "urn:second", first.trust["subject"], first.trust["scopes"])
    trust = %{"version" => 2, "principals" => [first.trust, second.trust]}
    assert {:ok, _} = Management.bind(first.bootstrap, %{first.payload | "trust" => trust})
    payload = %{"operation_id" => Ecto.UUID.generate()}

    for f <- [first, second] do
      token = command_token(f, payload)

      assert {:ok, %{"issuer" => issuer}} =
               Management.command(token, "directory:write", "test.effect", payload, fn _, _ ->
                 {:ok, %{"issuer" => f.trust["issuer"]}}
               end)

      assert issuer == f.trust["issuer"]

      assert {:ok, %{"receipts" => [%{"result" => %{"issuer" => ^issuer}}]}} =
               Management.operation(assertion(f), payload["operation_id"])
    end

    assert Repo.query!(
             "SELECT count(DISTINCT caller) FROM management_receipts WHERE kind='test.effect'"
           ).rows ==
             [[2]]
  end

  test "explicit deployment replacement fences old keys and removed principals in primary SQL" do
    f = v2_fixture()
    old = assertion(f.runtime, %{"scope" => ["runtime:write"]})
    assert {:ok, _} = Assertion.verify(old, Installation.current(), "runtime:write")

    directory =
      principal(f.directory, "urn:example:directory", "directory", f.directory.trust["scopes"])

    trust = %{"version" => 2, "principals" => [directory.trust, f.usage.trust]}
    replacement = replacement(f.id, 1, 2, trust)
    assert {:ok, result} = Trust.replace_from_deployment(replacement)
    assert {:ok, ^result} = Trust.replace_from_deployment(replacement)
    assert result["authority_epoch"] == 2

    assert Repo.query!("SELECT count(*) FROM management_receipts WHERE kind='trust.replace'").rows ==
             [[1]]

    assert {:error, :unauthenticated} =
             Assertion.verify(old, Installation.current(), "runtime:write")

    for removed <- [f.runtime, f.directory] do
      assert {:error, :unauthenticated} =
               Management.discover(assertion(removed, %{"epoch" => 2}))
    end

    assert {:ok, _} = Management.discover(assertion(directory, %{"epoch" => 2}))
    assert {:ok, _} = Trust.replace_from_deployment(replacement(f.id, 2, 3, trust))
    assert {:error, :superseded} = Trust.replace_from_deployment(replacement)
    assert Installation.current().authority_epoch == 3
  end

  test "legacy bindings stay v1 until a deployment-authorized migration commits" do
    f = bound_fixture()
    assert Installation.current().trust == f.trust

    assert Assertion.principal_id(f.trust, %{"iss" => "anything", "sub" => "directory"}) ==
             "directory"

    trust = %{"version" => 2, "principals" => [f.trust]}
    replacement = replacement(f.id, 1, 2, trust)

    assert {:error, :revision_conflict} =
             Trust.replace_from_deployment(%{
               replacement
               | "expected_epoch" => 2,
                 "authority_epoch" => 3
             })

    assert {:ok, {:error, :nested_transaction}} =
             Repo.transaction(fn -> Trust.replace_from_deployment(replacement) end)

    assert Installation.current().trust == f.trust
    assert {:ok, _} = Trust.replace_from_deployment(replacement)
    assert {:error, :unauthenticated} = Management.discover(assertion(f))
    assert {:ok, _} = Management.discover(assertion(f, %{"epoch" => 2}))
  end

  defp v2_fixture do
    f = managed_fixture()

    directory = %{
      f
      | trust: %{
          f.trust
          | "scopes" => ~w(capabilities:read operations:read directory:write authority:write)
        }
    }

    runtime =
      principal(
        f,
        "urn:example:runtime",
        "runtime",
        ~w(capabilities:read operations:read runtime:read runtime:write)
      )

    usage =
      principal(
        f,
        "urn:example:usage",
        "usage",
        ~w(capabilities:read operations:read usage:read usage:write)
      )

    trust = %{"version" => 2, "principals" => [directory.trust, runtime.trust, usage.trust]}
    assert {:ok, _} = Management.bind(f.bootstrap, %{f.payload | "trust" => trust})
    %{id: f.id, directory: directory, runtime: runtime, usage: usage, trust: trust}
  end

  defp principal(f, issuer, subject, scopes) do
    key = JOSE.JWK.generate_key({:ec, :secp256r1})
    {_, public} = key |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()

    %{
      f
      | key: key,
        trust: %{
          "issuer" => issuer,
          "subject" => subject,
          "scopes" => scopes,
          "keys" => [Map.put(public, "kid", "key-1")]
        }
    }
  end

  defp verify(f, scope),
    do: Assertion.verify(assertion(f, %{"scope" => [scope]}), Installation.current(), scope)

  defp replacement(id, expected, epoch, trust),
    do: %{
      "operation_id" => Ecto.UUID.generate(),
      "installation_id" => id,
      "expected_epoch" => expected,
      "authority_epoch" => epoch,
      "trust" => trust
    }

  defp command_token(f, payload, scope \\ "directory:write"),
    do:
      assertion(f, %{
        "jti" => payload["operation_id"],
        "operation" => "test.effect",
        "scope" => [scope],
        "request_sha256" => Base.encode16(Canonical.digest(payload), case: :lower)
      })
end
