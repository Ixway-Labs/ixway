defmodule Ixway.Gateway.CodexAccountsTest do
  # Each test writes its own account id into the shared tables, so they do not
  # collide with each other or with anything else.
  use ExUnit.Case, async: true

  alias Ixway.Gateway.CodexAccounts

  @key "key-1"
  @model "gpt-5-codex"

  defp put!(overrides \\ %{}) do
    id = Ecto.UUID.generate()
    now = System.system_time(:second)

    snapshot =
      Map.merge(
        %{
          revision: 1,
          state: "active",
          token_expires_at: now + 3600,
          access_token: "token",
          provider_account_id: id,
          checked_at: now,
          policy: %{
            "key_ids" => [@key],
            "models" => [@model],
            "foreground_reserve_percent" => 20
          },
          quota: %{
            "allowed" => true,
            "windows" => [%{"used_percent" => 10, "reset_at" => now + 300}]
          }
        },
        overrides
      )

    :ok = CodexAccounts.put(id, snapshot)
    id
  end

  defp diagnose(id, opts \\ []),
    do:
      CodexAccounts.diagnose(
        id,
        Keyword.get(opts, :key, @key),
        Keyword.get(opts, :model, @model),
        Keyword.get(opts, :priority, :interactive)
      )

  test "policy_refusal/3 refuses only a key or model outside the policy" do
    id = put!()
    assert is_nil(CodexAccounts.policy_refusal(id, @key, @model))
    assert CodexAccounts.policy_refusal(id, "other-key", @model) == :key_not_allowed
    assert CodexAccounts.policy_refusal(id, @key, "other-model") == :model_not_allowed

    # Quota, state and blocks are dispatch's to judge, not eligibility.
    paused = put!(%{state: "paused", quota: %{"allowed" => false, "windows" => []}})
    assert is_nil(CodexAccounts.policy_refusal(paused, @key, @model))

    # No key, or an account this node has not loaded, is not refused here.
    assert is_nil(CodexAccounts.policy_refusal(id, nil, @model))
    assert is_nil(CodexAccounts.policy_refusal(Ecto.UUID.generate(), @key, @model))
  end

  test "an account that can serve diagnoses ok, and authorize/4 agrees" do
    id = put!()
    assert {:ok, %{state: "active"}} = diagnose(id)

    assert {:ok, _headers, %{codex_account_id: ^id}} =
             CodexAccounts.authorize(id, @key, @model, :interactive)
  end

  test "each refusal names its own cause, and authorize/4 collapses all of them" do
    now = System.system_time(:second)

    cases = [
      {Ecto.UUID.generate(), [], :status_unknown},
      {put!(%{state: "paused"}), [], {:state, "paused"}},
      {put!(%{state: "reauth_required"}), [], {:state, "reauth_required"}},
      {put!(%{token_expires_at: now + 10}), [], :token_expiring},
      {put!(), [key: "someone-else"], :key_not_allowed},
      {put!(), [model: "gpt-other"], :model_not_allowed},
      {put!(%{checked_at: now - 600}), [], :quota_stale},
      {put!(%{quota: %{"allowed" => false, "windows" => []}}), [], :quota_denied},
      {put!(%{quota: %{"allowed" => true, "windows" => []}}), [], :quota_unreported},
      {put!(%{quota: %{"allowed" => true, "windows" => [window(100, now + 300)]}}), [],
       {:quota_exhausted, 100, now + 300, "unknown"}},
      {put!(%{quota: %{"allowed" => true, "windows" => [window(85, now + 300)]}}),
       [priority: :batch], {:reserved, 85, now + 300}},
      {put!(%{quota: %{"allowed" => true, "windows" => [window(10, now - 1)]}}), [],
       {:window_reset, now - 1}}
    ]

    for {id, opts, cause} <- cases do
      assert diagnose(id, opts) == {:error, cause}

      assert CodexAccounts.authorize(
               id,
               Keyword.get(opts, :key, @key),
               Keyword.get(opts, :model, @model),
               Keyword.get(opts, :priority, :interactive)
             ) == {:error, :codex_account_unavailable}
    end
  end

  @tag :regression
  test "an expired short window does not hide a weekly window that remains exhausted" do
    now = System.system_time(:second)
    weekly_refresh = now + 86_400

    id =
      put!(%{
        quota: %{
          "allowed" => false,
          "purchased_credit_state" => "available",
          "windows" => [window(100, now - 1), window(100, weekly_refresh)]
        }
      })

    assert {:error, {:quota_exhausted, 100, ^weekly_refresh, "unauthorized"}} = diagnose(id)
  end

  test "a batch request still passes below the foreground reserve an interactive one ignores" do
    now = System.system_time(:second)
    id = put!(%{quota: %{"allowed" => true, "windows" => [window(85, now + 300)]}})

    assert {:ok, _account} = diagnose(id)
    assert {:error, {:reserved, 85, _}} = diagnose(id, priority: :batch)
  end

  test "a provider refusal blocks the revision it was recorded against" do
    id = put!()
    :ok = CodexAccounts.block(id, 1, 429)
    assert diagnose(id) == {:error, {:blocked, 429}}
  end

  defp window(used, reset_at), do: %{"used_percent" => used, "reset_at" => reset_at}
end
