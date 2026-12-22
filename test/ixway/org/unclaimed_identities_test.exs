defmodule Ixway.Org.UnclaimedIdentitiesTest do
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe
  alias Ixway.Observe.Envelope
  alias Ixway.Org
  alias Ixway.Pricing.Table

  @model "unclaimed-priced-model"

  setup do
    on_exit(fn -> Observe.sync() end)

    {:ok, _} =
      Table.put_rows(
        for usage <- ~w(input output) do
          %{
            pattern: @model,
            usage_type: usage,
            usd_per_million: Decimal.new(10),
            effective_from: ~U[2026-01-01 00:00:00Z],
            provenance: "catalog"
          }
        end
      )

    {:ok, key, _} = Keys.create_key(%{name: "unclaimed-#{System.unique_integer([:positive])}"})
    %{key: key}
  end

  test "lists unclaimed asserted users and accounts by spend, never claimed ones", %{key: key} do
    settle!(key, asserted_user: "big-spender", tokens: 5000)
    settle!(key, asserted_user: "big-spender", tokens: 5000)
    settle!(key, asserted_user: "small-fry", tokens: 100)
    settle!(key, account_uuid: "acct-mid", tokens: 1000)
    settle!(key, asserted_user: "claimed-user", tokens: 9000)
    Observe.sync()

    {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Claimant"})

    {:ok, _} =
      Org.claim_identity(%{principal_id: person.id, kind: "asserted_user", value: "claimed-user"})

    rows = Org.unclaimed_identities()

    assert Enum.map(rows, &{&1.kind, &1.value}) ==
             [
               {"asserted_user", "big-spender"},
               {"account_uuid", "acct-mid"},
               {"asserted_user", "small-fry"}
             ]

    assert [%{requests: 2}, %{requests: 1}, %{requests: 1}] = rows
    assert Decimal.compare(hd(rows).cost_usd, Decimal.new(0)) == :gt

    assert [%{value: "big-spender"}] = Org.unclaimed_identities(limit: 1)
  end

  test "a claim removes the identity from the list", %{key: key} do
    settle!(key, asserted_user: "soon-claimed", tokens: 100)
    Observe.sync()
    assert [%{value: "soon-claimed"}] = Org.unclaimed_identities()

    {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Soon"})

    {:ok, _} =
      Org.claim_identity(%{principal_id: person.id, kind: "asserted_user", value: "soon-claimed"})

    assert Org.unclaimed_identities() == []
  end

  test "the window bounds the read", %{key: key} do
    settle!(key,
      asserted_user: "old-timer",
      tokens: 100,
      at: DateTime.add(DateTime.utc_now(), -20, :day)
    )

    Observe.sync()
    assert Org.unclaimed_identities() == []

    assert [%{value: "old-timer"}] =
             Org.unclaimed_identities(from: DateTime.add(DateTime.utc_now(), -30, :day))
  end

  defp settle!(key, opts) do
    at = Keyword.get(opts, :at, DateTime.utc_now())
    tokens = Keyword.fetch!(opts, :tokens)
    {session, assertions} = {Keyword.take(opts, [:account_uuid, :asserted_user]), %{}}

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: at,
      completed_at: at,
      status: :ok,
      http_status: 200,
      stream: false,
      session:
        Map.merge(
          %{
            id: "unclaimed-#{System.unique_integer([:positive])}",
            agent_id: nil,
            parent: nil,
            source: "client_header",
            assertions: assertions
          },
          Map.new(session)
        ),
      request_body: ~s({"model":"x","messages":[]}),
      egress_path: :passthrough,
      requested_model: @model,
      resolved_model: @model,
      key: key,
      usage_override: %{"input_tokens" => tokens, "output_tokens" => 1}
    })
  end
end
