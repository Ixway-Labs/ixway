defmodule Ixway.Codex.ContractSummaryTest do
  @moduledoc """
  `summarize/1` exists so an operator holding a login file is told what is in
  it — and, when it cannot be used, which one thing is wrong. `import/1`
  answers `:invalid_codex_import` for every fault, which is correct for a
  persistence guard and unusable as feedback.
  """
  use ExUnit.Case, async: true

  alias Ixway.Codex.Contract

  @account "00000000-0000-4000-8000-00000000c0de"

  defp access_token(auth_claims, expires) do
    body = Jason.encode!(%{"exp" => expires, "https://api.openai.com/auth" => auth_claims})
    "synthetic." <> Base.url_encode64(body, padding: false) <> ".signature"
  end

  # The shape `codex login` writes: tokens nested under "tokens", a null
  # OPENAI_API_KEY, and the plan carried in the access token's claims.
  defp login_file(overrides \\ %{}, auth_overrides \\ %{}, expires \\ nil) do
    expires = expires || System.system_time(:second) + 3_600

    auth =
      Map.merge(
        %{
          "chatgpt_account_id" => @account,
          "chatgpt_plan_type" => "pro",
          "chatgpt_user_id" => "user-synthetic-codex-0001"
        },
        auth_overrides
      )

    Map.merge(
      %{
        "auth_mode" => "chatgpt",
        "OPENAI_API_KEY" => nil,
        "tokens" => %{
          "access_token" => access_token(auth, expires),
          "refresh_token" => "synthetic-refresh-token",
          "account_id" => @account
        }
      },
      overrides
    )
  end

  test "reports the account, plan and expiry a Codex login file carries" do
    expires = System.system_time(:second) + 3_600

    assert {:ok, summary} = Contract.summarize(login_file(%{}, %{}, expires))

    assert summary.provider_account_id == @account
    assert summary.plan_type == "pro"
    assert summary.chatgpt_user_id == "user-synthetic-codex-0001"
    assert summary.token_expires_at == expires
    assert summary.expired? == false
    assert summary.auth_mode == "chatgpt"
  end

  test "accepts the file as raw JSON text, which is what an upload carries" do
    assert {:ok, summary} = Contract.summarize(Jason.encode!(login_file()))
    assert summary.provider_account_id == @account
  end

  test "an already-expired access token is reported, not refused" do
    # Ixway refreshes after import, so an expired access token is normal for a
    # file exported from an idle CLI — the operator should see it, not be
    # blocked by it.
    assert {:ok, summary} = Contract.summarize(login_file(%{}, %{}, 1_700_000_000))
    assert summary.expired? == true
  end

  test "an unrecognized plan name lands on unknown rather than being echoed" do
    file = login_file(%{}, %{"chatgpt_plan_type" => "some-future-tier"})
    assert {:ok, %{plan_type: "unknown"}} = Contract.summarize(file)
  end

  describe "naming the one thing wrong" do
    test "a file that is not JSON" do
      assert Contract.summarize("not json at all") == {:error, :unreadable_document}
      assert Contract.summarize(nil) == {:error, :unreadable_document}
    end

    test "an API-key login with no OAuth tokens" do
      file = %{"auth_mode" => "apikey", "OPENAI_API_KEY" => "sk-something"}
      assert Contract.summarize(file) == {:error, :no_access_token}
    end

    test "a login whose refresh token was not exported" do
      file = login_file() |> update_in(["tokens"], &Map.delete(&1, "refresh_token"))
      assert Contract.summarize(file) == {:error, :no_refresh_token}
    end

    test "an access token that is not a readable JWT" do
      file = put_in(login_file(), ["tokens", "access_token"], String.duplicate("x", 40))
      assert Contract.summarize(file) == {:error, :unreadable_access_token}
    end

    test "a token carrying no ChatGPT account" do
      file = login_file(%{}, %{"chatgpt_account_id" => nil})
      assert Contract.summarize(file) == {:error, :not_a_chatgpt_login}
    end

    test "a token and file that disagree about the account" do
      file = put_in(login_file(), ["tokens", "account_id"], "a-different-account")
      assert Contract.summarize(file) == {:error, :account_id_mismatch}
    end
  end

  test "a summary carries no token material, so it is safe to render" do
    {:ok, summary} = Contract.summarize(login_file())
    rendered = inspect(summary)

    refute rendered =~ "synthetic-refresh-token"
    refute rendered =~ "access_token"
    refute rendered =~ "synthetic."
  end
end
