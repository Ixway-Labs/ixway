defmodule Ixway.Audit.CodexTargetIntegrityTest do
  @moduledoc """
  The `codex target integrity` check: a managed Codex model is routable only
  when the account's policy, the account's backend in `gateway.topology` and
  the account's state agree. Each disagreement is silent on the request path
  — a 404 or a policy refusal — so the audit is where it shows.
  """

  # The registry is global ETS.
  use Ixway.DataCase, async: false

  import Ixway.CodexAccountFixture, only: [attrs: 3]

  alias Ixway.Audit
  alias Ixway.Codex.Accounts
  alias Ixway.Gateway.Registry

  @check "codex target integrity"

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    key = Ecto.UUID.generate()
    now = System.system_time(:second)
    {:ok, account} = Accounts.import(attrs(Ecto.UUID.generate(), key, now + 3600))
    %{account: account, key: key}
  end

  defp topology!(account, models) do
    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "codex-" <> account.id,
          codex_account_id: account.id,
          provider: :openai_codex,
          models: models
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()
  end

  defp results, do: Audit.check_results(nil, []) |> List.keyfind!(@check, 0) |> elem(1)

  defp findings, do: Enum.reject(results(), &match?({:note, _}, &1))

  test "a model the topology lists but the policy does not allow is a finding", %{
    account: account
  } do
    topology!(account, ["gpt-test", "gpt-6.1-sol"])

    assert [finding] = findings()
    assert finding =~ "codex-#{account.id} lists gpt-6.1-sol"
    assert finding =~ "model_not_allowed"
  end

  test "a model the policy allows but no backend lists is a finding", %{
    account: account
  } do
    {:ok, account} =
      Accounts.update_policy(account.id, %{
        "models" => ["gpt-test", "gpt-6.1-sol"],
        "key_ids" => account.policy["key_ids"],
        "marginal_usd_per_request" => 0,
        "scarcity_usd_per_request" => 0.02
      })

    topology!(account, ["gpt-test"])

    assert [finding] = findings()
    assert finding =~ "allows gpt-6.1-sol"
    assert finding =~ "codex-#{account.id} does not list"
    assert finding =~ "404"
  end

  test "an account that is not active is a note, and agreement is clean", %{
    account: account
  } do
    topology!(account, ["gpt-test"])

    assert findings() == []
    assert [{:note, note}] = results()
    assert note =~ "is pending"
  end

  test "a backend naming an account that does not exist is a finding", %{account: account} do
    missing = Ecto.UUID.generate()

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "codex-" <> missing,
          codex_account_id: missing,
          provider: :openai_codex,
          models: ["gpt-test"]
        },
        %{
          id: "codex-" <> account.id,
          codex_account_id: account.id,
          provider: :openai_codex,
          models: ["gpt-test"]
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    assert [finding] = findings()
    assert finding =~ "codex-#{missing} names Codex account #{missing}"
  end
end
