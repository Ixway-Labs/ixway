defmodule Ixway.CodexAccountFixture do
  @moduledoc false

  def attrs(identity, key, expires) do
    claims = %{
      "exp" => expires,
      "https://api.openai.com/auth" => %{"chatgpt_account_id" => identity}
    }

    %{
      "label" => "Synthetic economic account",
      "ownership_confirmed" => true,
      "credentials" => %{
        "tokens" => %{
          "access_token" =>
            "synthetic." <> Base.url_encode64(Jason.encode!(claims), padding: false) <> ".sig",
          "refresh_token" => "synthetic-refresh-token"
        }
      },
      "policy" => %{
        "models" => ["gpt-test"],
        "key_ids" => [key],
        "marginal_usd_per_request" => 0,
        "scarcity_usd_per_request" => 0.02
      }
    }
  end

  def usage(_, _) do
    {:ok,
     %{
       "plan_type" => "pro",
       "rate_limit" => %{
         "allowed" => true,
         "limit_reached" => false,
         "primary_window" => %{
           "used_percent" => 85,
           "reset_at" => System.system_time(:second) + 300
         }
       }
     }}
  end
end
